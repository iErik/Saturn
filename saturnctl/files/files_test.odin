package files

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/linux"
import "core:testing"
import "core:time"

@(private)
make_temp_tree :: proc(t: ^testing.T, tag: string) -> string {
	root := fmt.tprintf("/tmp/saturnctl-files-test-%d-%s", linux.getpid(), tag)
	_ = os.remove_all(root)
	err := os.make_directory(root)
	testing.expect_value(t, err, nil)
	return root
}

@(private)
touch_file :: proc(t: ^testing.T, path: string, content := "x") {
	err := os.write_entire_file(path, transmute([]u8)content)
	testing.expect_value(t, err, nil)
}

@(private)
mkdir_p :: proc(t: ^testing.T, path: string) {
	err := os.make_directory_all(path)
	testing.expect_value(t, err, nil)
}

@(test)
test_classify_and_ext :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	testing.expect_value(t, extract_ext_lower("notes.md"), "md")
	testing.expect_value(t, extract_ext_lower("archive.tar.gz"), "gz")
	testing.expect_value(t, extract_ext_lower(".bashrc"), "")
	testing.expect_value(t, extract_ext_lower("makefile"), "")
	testing.expect_value(t, extract_ext_lower("trailing."), "")

	testing.expect_value(t, classify_kind(true, "md"), File_Kind.Dir)
	testing.expect_value(t, classify_kind(false, "png"), File_Kind.Image)
	testing.expect_value(t, classify_kind(false, "mp4"), File_Kind.Video)
	testing.expect_value(t, classify_kind(false, "flac"), File_Kind.Audio)
	testing.expect_value(t, classify_kind(false, "odin"), File_Kind.Code)
	testing.expect_value(t, classify_kind(false, "md"), File_Kind.Text)
	testing.expect_value(t, classify_kind(false, "pdf"), File_Kind.Document)
	testing.expect_value(t, classify_kind(false, "pin"), File_Kind.Archive)
	testing.expect_value(t, classify_kind(false, "bin"), File_Kind.File)
}

@(test)
test_walk_prunes_hidden_junk_markers_and_symlinks :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	root := make_temp_tree(t, "walk")
	defer _ = os.remove_all(root)

	// Kept files & dirs.
	mkdir_p(t, strings.concatenate({root, "/Documents/Code/Saturn"}, context.temp_allocator))
	mkdir_p(t, strings.concatenate({root, "/Pictures"}, context.temp_allocator))
	touch_file(t, strings.concatenate({root, "/Documents/notes.md"}, context.temp_allocator))
	touch_file(t, strings.concatenate({root, "/Documents/Code/Saturn/main.odin"}, context.temp_allocator))
	touch_file(t, strings.concatenate({root, "/Pictures/wallpaper.png"}, context.temp_allocator))

	// Hidden dir & file (must be skipped).
	mkdir_p(t, strings.concatenate({root, "/.git/objects"}, context.temp_allocator))
	touch_file(t, strings.concatenate({root, "/.git/HEAD"}, context.temp_allocator))
	touch_file(t, strings.concatenate({root, "/.env"}, context.temp_allocator))

	// node_modules & __pycache__ (must be skipped).
	mkdir_p(t, strings.concatenate({root, "/Documents/node_modules/pkg"}, context.temp_allocator))
	touch_file(t, strings.concatenate({root, "/Documents/node_modules/pkg/index.js"}, context.temp_allocator))
	mkdir_p(t, strings.concatenate({root, "/Documents/__pycache__"}, context.temp_allocator))
	touch_file(t, strings.concatenate({root, "/Documents/__pycache__/a.pyc"}, context.temp_allocator))

	// CACHEDIR.TAG directory (entire dir must be skipped).
	mkdir_p(t, strings.concatenate({root, "/AppCache"}, context.temp_allocator))
	touch_file(t, strings.concatenate({root, "/AppCache/CACHEDIR.TAG"}, context.temp_allocator))
	touch_file(t, strings.concatenate({root, "/AppCache/blob.dat"}, context.temp_allocator))

	// Cargo project: keep src/main.rs, prune target/.
	mkdir_p(t, strings.concatenate({root, "/RustApp/src"}, context.temp_allocator))
	mkdir_p(t, strings.concatenate({root, "/RustApp/target/debug"}, context.temp_allocator))
	touch_file(t, strings.concatenate({root, "/RustApp/Cargo.toml"}, context.temp_allocator))
	touch_file(t, strings.concatenate({root, "/RustApp/src/main.rs"}, context.temp_allocator))
	touch_file(t, strings.concatenate({root, "/RustApp/target/debug/rustapp"}, context.temp_allocator))

	// Symlink loop pointing back to root (must never recurse or hang).
	loop_link := strings.clone_to_cstring(strings.concatenate({root, "/Documents/loop"}, context.temp_allocator), context.temp_allocator)
	target_cstr := strings.clone_to_cstring(root, context.temp_allocator)
	_ = linux.symlink(target_cstr, loop_link)

	snap, ifd := walk_root(Walk_Options{
		root          = root,
		watch_inotify = true,
	})
	defer destroy_snapshot(snap)
	defer if ifd >= 0 {
		linux.close(ifd)
	}

	testing.expect(t, snap != nil, "walk_root should return a snapshot")
	testing.expect(t, ifd >= 0, "inotify fd should be opened")
	testing.expect(t, snap.watches > 0, "at least root dir should be watched")
	testing.expect(t, !snap.truncated, "small tree should not be truncated")

	has_path :: proc(s: ^Snapshot, suffix: string) -> bool {
		for &e in s.entries {
			if strings.has_suffix(e.path, suffix) {
				return true
			}
		}
		return false
	}

	testing.expect(t, has_path(snap, "/Documents/notes.md"), "notes.md should be indexed")
	testing.expect(t, has_path(snap, "/Documents/Code/Saturn/main.odin"), "main.odin should be indexed")
	testing.expect(t, has_path(snap, "/Pictures/wallpaper.png"), "wallpaper.png should be indexed")
	testing.expect(t, has_path(snap, "/RustApp/src/main.rs"), "Rust src/main.rs should be indexed")

	testing.expect(t, !has_path(snap, "/.git/HEAD"), "hidden .git should be skipped")
	testing.expect(t, !has_path(snap, "/.env"), "hidden .env should be skipped")
	testing.expect(t, !has_path(snap, "/node_modules/pkg/index.js"), "node_modules should be skipped")
	testing.expect(t, !has_path(snap, "/__pycache__/a.pyc"), "__pycache__ should be skipped")
	testing.expect(t, !has_path(snap, "/AppCache/blob.dat"), "CACHEDIR.TAG dir should be skipped")
	testing.expect(t, !has_path(snap, "/RustApp/target/debug/rustapp"), "Cargo target/ should be pruned")
	testing.expect(t, !has_path(snap, "/Documents/loop"), "symlinks should be skipped")
}

@(test)
test_walk_bfs_truncation_keeps_shallow_entries :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	root := make_temp_tree(t, "bfs")
	defer _ = os.remove_all(root)

	mkdir_p(t, strings.concatenate({root, "/A/B/C/D"}, context.temp_allocator))
	touch_file(t, strings.concatenate({root, "/top.txt"}, context.temp_allocator))
	touch_file(t, strings.concatenate({root, "/A/B/C/D/deep.txt"}, context.temp_allocator))

	snap, _ := walk_root(Walk_Options{
		root        = root,
		max_entries = 2,
	})
	defer destroy_snapshot(snap)

	testing.expect(t, snap != nil)
	testing.expect(t, snap.truncated, "should mark truncated when hitting max_entries")
	testing.expect_value(t, len(snap.entries), 2)
	for &e in snap.entries {
		testing.expect_value(t, e.depth, u16(1))
	}
}

@(test)
test_search_ranking_and_queries :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	root := make_temp_tree(t, "search")
	defer _ = os.remove_all(root)

	mkdir_p(t, strings.concatenate({root, "/Documents"}, context.temp_allocator))
	mkdir_p(t, strings.concatenate({root, "/Code/Saturn"}, context.temp_allocator))
	mkdir_p(t, strings.concatenate({root, "/Code/Other"}, context.temp_allocator))
	mkdir_p(t, strings.concatenate({root, "/Apps/Pinboard"}, context.temp_allocator))

	touch_file(t, strings.concatenate({root, "/Documents/notes.md"}, context.temp_allocator))
	touch_file(t, strings.concatenate({root, "/Documents/meeting_notes_2026.txt"}, context.temp_allocator))
	touch_file(t, strings.concatenate({root, "/Code/Saturn/main.odin"}, context.temp_allocator))
	touch_file(t, strings.concatenate({root, "/Code/Other/main.odin"}, context.temp_allocator))
	touch_file(t, strings.concatenate({root, "/Apps/Pinboard/pinboard.luau"}, context.temp_allocator))
	touch_file(t, strings.concatenate({root, "/Apps/Pinboard/GlassSurface.qml"}, context.temp_allocator))

	snap, _ := walk_root(Walk_Options{root = root})
	defer destroy_snapshot(snap)
	testing.expect(t, snap != nil)

	// 1. Exact stem ("notes") ranks notes.md above meeting_notes_2026.txt.
	r1 := search_snapshot(snap, "notes", {limit = 10}, context.temp_allocator)
	testing.expect(t, len(r1) >= 2, "expected at least 2 matches for 'notes'")
	testing.expect_value(t, r1[0].name, "notes.md")
	testing.expect_value(t, r1[0].dir, "~/Documents")

	// 2. Multi-token query ("saturn main") puts Saturn/main.odin first.
	r2 := search_snapshot(snap, "saturn main", {limit = 10}, context.temp_allocator)
	testing.expect(t, len(r2) >= 1, "expected match for 'saturn main'")
	testing.expect(t, strings.has_suffix(r2[0].path, "/Code/Saturn/main.odin"), "expected Saturn/main.odin first")

	// 3. Path-slash query ("code/saturn/main").
	r3 := search_snapshot(snap, "code/saturn/main", {limit = 10}, context.temp_allocator)
	testing.expect(t, len(r3) == 1)
	testing.expect(t, strings.has_suffix(r3[0].path, "/Code/Saturn/main.odin"))

	// 4. Fuzzy subsequence ("pnbd" matches Pinboard dir & pinboard.luau; "pblu" matches pinboard.luau).
	r4 := search_snapshot(snap, "pnbd", {limit = 10}, context.temp_allocator)
	testing.expect(t, len(r4) >= 2, "expected fuzzy matches for 'pnbd'")
	testing.expect_value(t, r4[0].name, "Pinboard")
	testing.expect_value(t, r4[1].name, "pinboard.luau")

	r4b := search_snapshot(snap, "pblu", {limit = 10}, context.temp_allocator)
	testing.expect(t, len(r4b) >= 1, "expected fuzzy match for 'pblu'")
	testing.expect_value(t, r4b[0].name, "pinboard.luau")

	// 5. camelCase word boundary ("surface") matches GlassSurface.qml.
	r5 := search_snapshot(snap, "surface", {limit = 10}, context.temp_allocator)
	testing.expect(t, len(r5) >= 1, "expected match for 'surface'")
	testing.expect_value(t, r5[0].name, "GlassSurface.qml")

	// 6. dirs_only returns only directories.
	r6 := search_snapshot(snap, "doc", {limit = 10, dirs_only = true}, context.temp_allocator)
	testing.expect(t, len(r6) >= 1)
	for hit in r6 {
		testing.expect(t, hit.is_dir, "dirs_only must exclude files")
	}

	// 7. Empty query returns shallow items.
	r7 := search_snapshot(snap, "", {limit = 5}, context.temp_allocator)
	testing.expect(t, len(r7) > 0, "empty query should return shallow entries")
}

@(test)
test_service_async_index_and_inotify_refresh :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	root := make_temp_tree(t, "svc")
	defer _ = os.remove_all(root)

	touch_file(t, strings.concatenate({root, "/initial.txt"}, context.temp_allocator))

	svc := create(Service_Options{root = root})
	testing.expect(t, svc != nil)
	defer destroy(svc)

	// Wait for the background worker to complete the initial snapshot.
	wait_swap :: proc(s: ^Service) -> bool {
		for _ in 0 ..< 100 {
			old_ifd, _, swapped := on_done(s)
			if swapped {
				if old_ifd >= 0 {
					linux.close(old_ifd)
				}
				return true
			}
			time.sleep(10 * time.Millisecond)
		}
		return false
	}

	testing.expect(t, wait_swap(svc), "initial background index should complete")

	res1 := search(svc, "initial", {limit = 5}, context.temp_allocator)
	testing.expect(t, res1.ready)
	testing.expect_value(t, len(res1.results), 1)
	testing.expect_value(t, res1.results[0].name, "initial.txt")

	// Create a new file and confirm inotify detects it and triggers refresh.
	touch_file(t, strings.concatenate({root, "/brand_new_report.pdf"}, context.temp_allocator))
	time.sleep(20 * time.Millisecond)
	testing.expect(t, on_inotify(svc), "inotify should report newly created file")

	// Simulate debounce timer firing immediately.
	on_debounce(svc)
	testing.expect(t, wait_swap(svc), "reindex after inotify should complete")

	res2 := search(svc, "brand_new", {limit = 5}, context.temp_allocator)
	testing.expect_value(t, len(res2.results), 1)
	testing.expect_value(t, res2.results[0].name, "brand_new_report.pdf")
	testing.expect_value(t, res2.results[0].kind, "document")
}
