package tests

import "base:runtime"

import "core:mem/virtual"
import "core:odin/ast"
import "core:odin/parser"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

import "src:common"
import "src:server"

@(private = "file")
workspace_index_test_mutex: sync.Mutex

@(private = "file")
wait_for_workspace_index_ready :: proc(t: ^testing.T, timeout := 5 * time.Second) -> bool {
	deadline := time.tick_add(time.tick_now(), timeout)
	for !server.workspace_index_is_ready() {
		if time.tick_since(deadline) >= 0 {
			testing.expect(t, false, "timed out waiting for workspace index ready")
			return false
		}
		time.sleep(5 * time.Millisecond)
	}
	return true
}

@(test)
workspace_index_cache_roundtrip_update_and_prune :: proc(t: ^testing.T) {
	sync.guard(&when_docs_global_test_mutex)
	sync.guard(&workspace_index_test_mutex)
	previous_allocator := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = previous_allocator

	root, err := os.make_directory_temp("", "ols-ws-index-cache-*", context.temp_allocator)
	if !testing.expect(t, err == nil) do return
	defer os.remove_all(root)

	pkg_a, _ := filepath.join({root, "pkg_a"}, context.temp_allocator)
	pkg_b, _ := filepath.join({root, "pkg_b"}, context.temp_allocator)
	skip_dir, _ := filepath.join({root, "node_modules"}, context.temp_allocator)
	cache_file, _ := filepath.join({root, "test-index.bin"}, context.temp_allocator)
	if !testing.expect(t, os.make_directory(pkg_a) == nil) do return
	if !testing.expect(t, os.make_directory(pkg_b) == nil) do return
	if !testing.expect(t, os.make_directory(skip_dir) == nil) do return

	file_a, _ := filepath.join({pkg_a, "alpha.odin"}, context.temp_allocator)
	file_b, _ := filepath.join({pkg_b, "beta.odin"}, context.temp_allocator)
	file_c, _ := filepath.join({pkg_b, "gamma.odin"}, context.temp_allocator)
	file_skip, _ := filepath.join({skip_dir, "ignored.odin"}, context.temp_allocator)

	testing.expect(t, os.write_entire_file(file_a, "package pkg_a\nAlpha_Proc :: proc() {}\nAlpha_Struct :: struct {}\n") == nil)
	testing.expect(t, os.write_entire_file(file_b, "package pkg_b\nimport \"../pkg_a\"\nBeta_Const :: 42\n") == nil)
	testing.expect(t, os.write_entire_file(file_c, "package pkg_b\nGamma_Enum :: enum { One }\n") == nil)
	testing.expect(t, os.write_entire_file(file_skip, "package ignored\nShould_Not_Appear :: proc() {}\n") == nil)

	old_folders := common.config.workspace_folders
	old_collections := common.config.collections
	old_cache_override := server.workspace_index.cache_path_override
	common.config.workspace_folders = make([dynamic]common.WorkspaceFolder, context.temp_allocator)
	append(&common.config.workspace_folders, common.WorkspaceFolder{uri = common.create_uri(root, context.temp_allocator).uri})
	ws_col_path := strings.clone(pkg_a, context.allocator)
	defer delete(ws_col_path, context.allocator)
	common.config.collections = make(map[string]string, context.temp_allocator)
	common.config.collections["ws_col"] = ws_col_path
	server.workspace_index.cache_path_override = cache_file
	defer {
		server.workspace_index_shutdown()
		server.workspace_index.cache_path_override = old_cache_override
		common.config.workspace_folders = old_folders
		common.config.collections = old_collections
	}

	// Cold build + save cache.
	server.workspace_index_start_background(&common.config, nil)
	if !wait_for_workspace_index_ready(t) do return
	testing.expect(t, os.exists(cache_file))

	syms, ok := server.get_workspace_symbols("Alpha")
	testing.expect(t, ok)
	testing.expect(t, len(syms) >= 2)

	skipped_syms, skip_ok := server.get_workspace_symbols("Should_Not_Appear")
	testing.expect(t, skip_ok)
	testing.expect_value(t, len(skipped_syms), 0)

	// Flush pending package aliases populated by background thread.
	server.flush_pending_package_aliases()
	defer server.clear_all_package_aliases()
	col_aliases, col_ok := server.build_cache.pkg_aliases["ws_col"]
	testing.expect(t, col_ok)
	testing.expect(t, len(col_aliases) > 0)

	// Shutdown clears in-memory state while keeping cache on disk.
	server.workspace_index_shutdown()

	// Modify file_b (with different size so mtime granularity can't mask it) and delete file_c.
	testing.expect(t, os.write_entire_file(file_b, "package pkg_b\nimport \"../pkg_a\"\nBeta_Renamed_Proc :: proc() {}\n") == nil)
	testing.expect(t, os.remove(file_c) == nil)

	// Warm reload from cache.
	server.workspace_index_start_background(&common.config, nil)
	if !wait_for_workspace_index_ready(t) do return

	alpha_warm, alpha_ok := server.get_workspace_symbols("Alpha_Proc")
	testing.expect(t, alpha_ok)
	testing.expect(t, len(alpha_warm) == 1)
	testing.expect_value(t, alpha_warm[0].kind, server.SymbolKind.Function)

	beta_old, _ := server.get_workspace_symbols("Beta_Const")
	testing.expect_value(t, len(beta_old), 0)
	beta_new, beta_ok := server.get_workspace_symbols("Beta_Renamed_Proc")
	testing.expect(t, beta_ok)
	testing.expect_value(t, len(beta_new), 1)

	gamma_pruned, _ := server.get_workspace_symbols("Gamma_Enum")
	testing.expect_value(t, len(gamma_pruned), 0)
}

@(test)
workspace_index_incremental_ast_update_and_reference_candidates :: proc(t: ^testing.T) {
	sync.guard(&when_docs_global_test_mutex)
	sync.guard(&workspace_index_test_mutex)
	previous_allocator := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = previous_allocator

	root, err := os.make_directory_temp("", "ols-ws-index-inc-*", context.temp_allocator)
	if !testing.expect(t, err == nil) do return
	defer os.remove_all(root)

	lib_dir, _ := filepath.join({root, "lib"}, context.temp_allocator)
	app_dir, _ := filepath.join({root, "app"}, context.temp_allocator)
	other_dir, _ := filepath.join({root, "other"}, context.temp_allocator)
	cache_file, _ := filepath.join({root, "inc-index.bin"}, context.temp_allocator)
	if !testing.expect(t, os.make_directory(lib_dir) == nil) do return
	if !testing.expect(t, os.make_directory(app_dir) == nil) do return
	if !testing.expect(t, os.make_directory(other_dir) == nil) do return

	lib_file, _ := filepath.join({lib_dir, "lib.odin"}, context.temp_allocator)
	app_file, _ := filepath.join({app_dir, "main.odin"}, context.temp_allocator)
	other_file, _ := filepath.join({other_dir, "other.odin"}, context.temp_allocator)

	testing.expect(t, os.write_entire_file(lib_file, "package lib\nTarget :: proc() {}\n") == nil)
	testing.expect(t, os.write_entire_file(app_file, "package app\nmain :: proc() {}\n") == nil)
	testing.expect(t, os.write_entire_file(other_file, "package other\nOther :: proc() {}\n") == nil)

	old_folders := common.config.workspace_folders
	old_collections := common.config.collections
	old_documents := server.document_storage.documents
	old_free_allocators := server.document_storage.free_allocators
	old_cache_override := server.workspace_index.cache_path_override
	common.config.workspace_folders = make([dynamic]common.WorkspaceFolder, context.temp_allocator)
	append(&common.config.workspace_folders, common.WorkspaceFolder{uri = common.create_uri(root, context.temp_allocator).uri})
	common.config.collections = make(map[string]string, context.temp_allocator)
	server.document_storage.documents = make(map[string]server.Document)
	server.document_storage.free_allocators = nil
	server.workspace_index.cache_path_override = cache_file
	builtin_path := server.get_builtin_path()
	defer delete(builtin_path)
	server.setup_index(builtin_path)
	defer {
		server.document_storage_shutdown()
		server.workspace_index_shutdown()
		server.free_index()
		server.document_storage.documents = old_documents
		server.document_storage.free_allocators = old_free_allocators
		server.workspace_index.cache_path_override = old_cache_override
		common.config.workspace_folders = old_folders
		common.config.collections = old_collections
	}

	server.workspace_index_start_background(&common.config, nil)
	if !wait_for_workspace_index_ready(t) do return

	norm_lib_file := server.workspace_index_normalize_path(lib_file)
	norm_app_file := server.workspace_index_normalize_path(app_file)
	norm_other_file := server.workspace_index_normalize_path(other_file)

	// Initially app does not import lib.
	cands := make(map[string]struct{}, context.temp_allocator)
	server.collect_workspace_reference_candidates(lib_dir, &cands)
	testing.expect(t, norm_lib_file in cands)
	testing.expect(t, norm_app_file not_in cands)
	testing.expect(t, norm_other_file not_in cands)

	// Incrementally update app from AST adding import "../lib" and new symbol.
	app_new_src := "package app\nimport \"../lib\"\n@(private = \"file\")\nInc_New_Symbol :: proc() {}\n"
	arena: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) do return
	defer virtual.arena_destroy(&arena)
	app_ast := ast.File{fullpath = app_file, src = app_new_src}
	{
		prev_a := context.allocator
		prev_t := context.temp_allocator
		context.allocator = virtual.arena_allocator(&arena)
		context.temp_allocator = virtual.arena_allocator(&arena)
		p := parser.Parser{flags = {.Optional_Semicolons}}
		testing.expect(t, parser.parse_file(&p, &app_ast))
		context.allocator = prev_a
		context.temp_allocator = prev_t
	}
	server.workspace_index_update_file_from_ast(app_file, app_ast, app_new_src, &common.config)

	// Check reverse importers_by_pkg and workspace/symbol updated immediately.
	cands_after := make(map[string]struct{}, context.temp_allocator)
	server.collect_workspace_reference_candidates(lib_dir, &cands_after)
	testing.expect(t, norm_lib_file in cands_after)
	testing.expect(t, norm_app_file in cands_after)
	testing.expect(t, norm_other_file not_in cands_after)

	found_inc, inc_ok := server.get_workspace_symbols("Inc_New_Symbol")
	testing.expect(t, inc_ok)
	testing.expect_value(t, len(found_inc), 1)
	testing.expect_value(t, found_inc[0].kind, server.SymbolKind.Function)

	// Live open-document overlay removes import without saving to disk.
	app_uri := common.create_uri(app_file, context.temp_allocator)
	if !testing.expect(t, server.document_open(app_uri.uri, strings.clone("package app\n"), &common.config, nil) == .None) do return
	cands_overlay := make(map[string]struct{}, context.temp_allocator)
	server.collect_workspace_reference_candidates(lib_dir, &cands_overlay)
	testing.expect(t, norm_lib_file in cands_overlay)
	testing.expect(t, norm_app_file not_in cands_overlay)
	if !testing.expect(t, server.document_close(app_uri.uri) == .None) do return

	// Remove file from index.
	server.workspace_index_remove_file(app_file)
	removed_syms, _ := server.get_workspace_symbols("Inc_New_Symbol")
	testing.expect_value(t, len(removed_syms), 0)
}

@(test)
when_const_cache_hits_and_invalidates :: proc(t: ^testing.T) {
	sync.guard(&when_docs_global_test_mutex)
	sync.guard(&workspace_index_test_mutex)
	previous_allocator := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = previous_allocator

	root, err := os.make_directory_temp("", "ols-when-cache-*", context.temp_allocator)
	if !testing.expect(t, err == nil) do return
	defer os.remove_all(root)

	config_file, _ := filepath.join({root, "cfg.odin"}, context.temp_allocator)
	gated_file, _ := filepath.join({root, "gated.odin"}, context.temp_allocator)
	testing.expect(t, os.write_entire_file(config_file, "package p\nFLAG :: false\n") == nil)
	testing.expect(t, os.write_entire_file(gated_file, "#+when FLAG\npackage p\nX :: 1\n") == nil)

	server.when_const_cache_clear()
	defer server.when_const_cache_clear()

	// First call populates cache with FLAG = false -> excluded.
	testing.expect(t, server.file_when_tags_exclude("#+when FLAG\npackage p\nX :: 1\n", gated_file))

	// Flip sibling file on disk without invalidating -> cache hit still returns excluded.
	testing.expect(t, os.write_entire_file(config_file, "package p\nFLAG :: true\n") == nil)
	testing.expect(t, server.file_when_tags_exclude("#+when FLAG\npackage p\nX :: 1\n", gated_file))

	// Invalidate directory -> re-scans and sees FLAG = true -> included.
	server.when_const_cache_invalidate_dir(root)
	testing.expect(t, !server.file_when_tags_exclude("#+when FLAG\npackage p\nX :: 1\n", gated_file))
}

@(test)
workspace_index_ignores_corrupt_cache_and_classifies_symbols :: proc(t: ^testing.T) {
	sync.guard(&when_docs_global_test_mutex)
	sync.guard(&workspace_index_test_mutex)
	previous_allocator := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = previous_allocator

	root, err := os.make_directory_temp("", "ols-ws-index-corrupt-*", context.temp_allocator)
	if !testing.expect(t, err == nil) do return
	defer os.remove_all(root)

	pkg_dir, _ := filepath.join({root, "pkg"}, context.temp_allocator)
	cache_file, _ := filepath.join({root, "corrupt.bin"}, context.temp_allocator)
	if !testing.expect(t, os.make_directory(pkg_dir) == nil) do return

	src_file, _ := filepath.join({pkg_dir, "kinds.odin"}, context.temp_allocator)
	src := `package pkg
My_Proc :: proc() {}
My_Struct :: struct { x: int }
My_Enum :: enum { A, B }
My_Union :: union { int, f32 }
MY_CONST :: 123
my_var: int
@(private = "file")
Priv_File_Proc :: proc() {}
@(private)
Priv_Pkg_Proc :: proc() {}
when true {
	In_When_Proc :: proc() {}
}
foreign {
	Foreign_Proc :: proc() ---
}
`
	testing.expect(t, os.write_entire_file(src_file, src) == nil)
	testing.expect(t, os.write_entire_file(cache_file, "OLSI\x99\x00\x00\x00garbage") == nil)

	old_folders := common.config.workspace_folders
	old_collections := common.config.collections
	old_cache_override := server.workspace_index.cache_path_override
	common.config.workspace_folders = make([dynamic]common.WorkspaceFolder, context.temp_allocator)
	append(&common.config.workspace_folders, common.WorkspaceFolder{uri = common.create_uri(root, context.temp_allocator).uri})
	common.config.collections = make(map[string]string, context.temp_allocator)
	server.workspace_index.cache_path_override = cache_file
	defer {
		server.workspace_index_shutdown()
		server.workspace_index.cache_path_override = old_cache_override
		common.config.workspace_folders = old_folders
		common.config.collections = old_collections
	}

	server.workspace_index_start_background(&common.config, nil)
	if !wait_for_workspace_index_ready(t) do return

	arena: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) do return
	defer virtual.arena_destroy(&arena)
	parsed := ast.File{fullpath = src_file, src = src}
	{
		prev_a := context.allocator
		prev_t := context.temp_allocator
		context.allocator = virtual.arena_allocator(&arena)
		context.temp_allocator = virtual.arena_allocator(&arena)
		p := parser.Parser{flags = {.Optional_Semicolons}}
		testing.expect(t, parser.parse_file(&p, &parsed))
		context.allocator = prev_a
		context.temp_allocator = prev_t
	}
	syms := server.extract_workspace_index_symbols(parsed, src)
	defer {
		for s in syms do delete(s.name, runtime.default_allocator())
		delete(syms)
	}

	find_sym := proc(syms: []server.Workspace_Index_Symbol, name: string) -> (server.Workspace_Index_Symbol, bool) {
		for s in syms {
			if s.name == name do return s, true
		}
		return {}, false
	}

	s, ok := find_sym(syms[:], "My_Proc")
	testing.expect(t, ok && s.kind == .Function)
	s, ok = find_sym(syms[:], "My_Struct")
	testing.expect(t, ok && s.kind == .Struct)
	s, ok = find_sym(syms[:], "My_Enum")
	testing.expect(t, ok && s.kind == .Enum)
	s, ok = find_sym(syms[:], "My_Union")
	testing.expect(t, ok && s.kind == .Enum)
	s, ok = find_sym(syms[:], "MY_CONST")
	testing.expect(t, ok && s.kind == .Constant)
	s, ok = find_sym(syms[:], "my_var")
	testing.expect(t, ok && s.kind == .Variable)
	s, ok = find_sym(syms[:], "Priv_File_Proc")
	testing.expect(t, ok && s.private_file && !s.private_package)
	s, ok = find_sym(syms[:], "Priv_Pkg_Proc")
	testing.expect(t, ok && s.private_package && !s.private_file)
	s, ok = find_sym(syms[:], "In_When_Proc")
	testing.expect(t, ok && s.kind == .Function)
	s, ok = find_sym(syms[:], "Foreign_Proc")
	testing.expect(t, ok && s.kind == .Function)
}

@(private = "file")
slice_contains_string :: proc(items: []string, target: string) -> bool {
	for item in items {
		if item == target {
			return true
		}
	}
	return false
}

@(test)
workspace_index_skips_dot_directories :: proc(t: ^testing.T) {
	sync.guard(&when_docs_global_test_mutex)
	sync.guard(&workspace_index_test_mutex)
	previous_allocator := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = previous_allocator

	root, err := os.make_directory_temp("", "ols-ws-index-dot-*", context.temp_allocator)
	if !testing.expect(t, err == nil) do return
	defer os.remove_all(root)

	tool_cache_dir, _ := filepath.join({root, ".tool_cache"}, context.temp_allocator)
	hidden_dir, _ := filepath.join({root, ".hidden_pkg"}, context.temp_allocator)
	good_dir, _ := filepath.join({root, "pkg"}, context.temp_allocator)
	cache_file, _ := filepath.join({root, "dot-index.bin"}, context.temp_allocator)
	if !testing.expect(t, os.make_directory(tool_cache_dir) == nil) do return
	if !testing.expect(t, os.make_directory(hidden_dir) == nil) do return
	if !testing.expect(t, os.make_directory(good_dir) == nil) do return

	ignored_tc, _ := filepath.join({tool_cache_dir, "ignored.odin"}, context.temp_allocator)
	ignored_h, _ := filepath.join({hidden_dir, "hidden.odin"}, context.temp_allocator)
	good_file, _ := filepath.join({good_dir, "good.odin"}, context.temp_allocator)

	testing.expect(t, os.write_entire_file(ignored_tc, "package tc\nDot_Tool_Cache_Proc :: proc() {}\n") == nil)
	testing.expect(t, os.write_entire_file(ignored_h, "package hidden\nDot_Hidden_Proc :: proc() {}\n") == nil)
	testing.expect(t, os.write_entire_file(good_file, "package pkg\nDot_Good_Proc :: proc() {}\n") == nil)

	old_folders := common.config.workspace_folders
	old_collections := common.config.collections
	old_cache_override := server.workspace_index.cache_path_override
	common.config.workspace_folders = make([dynamic]common.WorkspaceFolder, context.temp_allocator)
	append(&common.config.workspace_folders, common.WorkspaceFolder{uri = common.create_uri(root, context.temp_allocator).uri})
	common.config.collections = make(map[string]string, context.temp_allocator)
	server.workspace_index.cache_path_override = cache_file
	defer {
		server.workspace_index_shutdown()
		server.workspace_index.cache_path_override = old_cache_override
		common.config.workspace_folders = old_folders
		common.config.collections = old_collections
	}

	server.workspace_index_start_background(&common.config, nil)
	if !wait_for_workspace_index_ready(t) do return

	good_syms, good_ok := server.get_workspace_symbols("Dot_Good_Proc")
	testing.expect(t, good_ok)
	testing.expect_value(t, len(good_syms), 1)

	tc_syms, tc_ok := server.get_workspace_symbols("Dot_Tool_Cache_Proc")
	testing.expect(t, tc_ok)
	testing.expect_value(t, len(tc_syms), 0)

	hidden_syms, hidden_ok := server.get_workspace_symbols("Dot_Hidden_Proc")
	testing.expect(t, hidden_ok)
	testing.expect_value(t, len(hidden_syms), 0)
}

@(test)
workspace_index_parallel_cold_index_and_reverse_imports :: proc(t: ^testing.T) {
	sync.guard(&when_docs_global_test_mutex)
	sync.guard(&workspace_index_test_mutex)
	previous_allocator := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = previous_allocator

	root, err := os.make_directory_temp("", "ols-ws-index-par-*", context.temp_allocator)
	if !testing.expect(t, err == nil) do return
	defer os.remove_all(root)

	common_dir, _ := filepath.join({root, "common_lib"}, context.temp_allocator)
	cache_file, _ := filepath.join({root, "par-index.bin"}, context.temp_allocator)
	if !testing.expect(t, os.make_directory(common_dir) == nil) do return
	common_file, _ := filepath.join({common_dir, "common.odin"}, context.temp_allocator)
	testing.expect(t, os.write_entire_file(common_file, "package common_lib\nCommon_Helper :: proc() {}\n") == nil)

	FILE_COUNT :: 32
	expected_paths := make([]string, FILE_COUNT, context.temp_allocator)
	for i in 0 ..< FILE_COUNT {
		digits := [2]u8{u8('0' + (i / 10)), u8('0' + (i % 10))}
		pkg_name := strings.concatenate({"pkg_", string(digits[:])}, context.temp_allocator)
		pkg_dir, _ := filepath.join({root, pkg_name}, context.temp_allocator)
		if !testing.expect(t, os.make_directory(pkg_dir) == nil) do return
		file_path, _ := filepath.join({pkg_dir, "mod.odin"}, context.temp_allocator)
		expected_paths[i] = server.workspace_index_normalize_path(file_path)

		b: strings.Builder
		strings.builder_init(&b, context.temp_allocator)
		strings.write_string(&b, "package ")
		strings.write_string(&b, pkg_name)
		strings.write_string(&b, "\nimport \"../common_lib\"\nPar_Sym_")
		strings.write_bytes(&b, digits[:])
		strings.write_string(&b, " :: proc() { common_lib.Common_Helper() }\n")
		testing.expect(t, os.write_entire_file(file_path, strings.to_string(b)) == nil)
	}

	old_folders := common.config.workspace_folders
	old_collections := common.config.collections
	old_documents := server.document_storage.documents
	old_free_allocators := server.document_storage.free_allocators
	old_cache_override := server.workspace_index.cache_path_override
	common.config.workspace_folders = make([dynamic]common.WorkspaceFolder, context.temp_allocator)
	append(&common.config.workspace_folders, common.WorkspaceFolder{uri = common.create_uri(root, context.temp_allocator).uri})
	common.config.collections = make(map[string]string, context.temp_allocator)
	server.document_storage.documents = make(map[string]server.Document)
	server.document_storage.free_allocators = nil
	server.workspace_index.cache_path_override = cache_file
	defer {
		server.document_storage_shutdown()
		server.workspace_index_shutdown()
		server.document_storage.documents = old_documents
		server.document_storage.free_allocators = old_free_allocators
		server.workspace_index.cache_path_override = old_cache_override
		common.config.workspace_folders = old_folders
		common.config.collections = old_collections
	}

	server.workspace_index_start_background(&common.config, nil)
	if !wait_for_workspace_index_ready(t) do return

	for i in 0 ..< FILE_COUNT {
		digits := [2]u8{u8('0' + (i / 10)), u8('0' + (i % 10))}
		sym_name := strings.concatenate({"Par_Sym_", string(digits[:])}, context.temp_allocator)
		syms, ok := server.get_workspace_symbols(sym_name)
		testing.expect(t, ok)
		testing.expect_value(t, len(syms), 1)
		if len(syms) == 1 {
			testing.expect_value(t, syms[0].kind, server.SymbolKind.Function)
		}
	}

	cands := make(map[string]struct{}, context.temp_allocator)
	server.collect_workspace_reference_candidates(common_dir, &cands)
	norm_common := server.workspace_index_normalize_path(common_file)
	testing.expect(t, norm_common in cands)
	for p in expected_paths {
		testing.expect(t, p in cands)
	}
}

@(test)
workspace_index_warm_start_skips_cache_rewrite :: proc(t: ^testing.T) {
	sync.guard(&when_docs_global_test_mutex)
	sync.guard(&workspace_index_test_mutex)
	previous_allocator := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = previous_allocator

	root, err := os.make_directory_temp("", "ols-ws-index-clean-*", context.temp_allocator)
	if !testing.expect(t, err == nil) do return
	defer os.remove_all(root)

	pkg_dir, _ := filepath.join({root, "pkg"}, context.temp_allocator)
	cache_file, _ := filepath.join({root, "clean-index.bin"}, context.temp_allocator)
	if !testing.expect(t, os.make_directory(pkg_dir) == nil) do return
	src_file, _ := filepath.join({pkg_dir, "main.odin"}, context.temp_allocator)
	testing.expect(t, os.write_entire_file(src_file, "package pkg\nStable_Proc :: proc() {}\n") == nil)

	old_folders := common.config.workspace_folders
	old_collections := common.config.collections
	old_cache_override := server.workspace_index.cache_path_override
	common.config.workspace_folders = make([dynamic]common.WorkspaceFolder, context.temp_allocator)
	append(&common.config.workspace_folders, common.WorkspaceFolder{uri = common.create_uri(root, context.temp_allocator).uri})
	common.config.collections = make(map[string]string, context.temp_allocator)
	server.workspace_index.cache_path_override = cache_file
	defer {
		server.workspace_index_shutdown()
		server.workspace_index.cache_path_override = old_cache_override
		common.config.workspace_folders = old_folders
		common.config.collections = old_collections
	}

	// Cold start creates cache.
	server.workspace_index_start_background(&common.config, nil)
	if !wait_for_workspace_index_ready(t) do return
	fi_before, stat_err1 := os.stat(cache_file, context.temp_allocator)
	if !testing.expect(t, stat_err1 == nil) do return
	server.workspace_index_shutdown()

	// Sleep so any accidental rewrite would have a distinct mtime.
	time.sleep(20 * time.Millisecond)

	// Warm start with 0 changes must NOT rewrite cache file.
	server.workspace_index_start_background(&common.config, nil)
	if !wait_for_workspace_index_ready(t) do return
	fi_after, stat_err2 := os.stat(cache_file, context.temp_allocator)
	if !testing.expect(t, stat_err2 == nil) do return
	testing.expect_value(t, time.to_unix_nanoseconds(fi_after.modification_time), time.to_unix_nanoseconds(fi_before.modification_time))

	syms, ok := server.get_workspace_symbols("Stable_Proc")
	testing.expect(t, ok)
	testing.expect_value(t, len(syms), 1)
}

@(test)
workspace_index_collection_aliases_v2_cache :: proc(t: ^testing.T) {
	sync.guard(&when_docs_global_test_mutex)
	sync.guard(&workspace_index_test_mutex)
	previous_allocator := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = previous_allocator

	ws_root, err1 := os.make_directory_temp("", "ols-ws-col-ws-*", context.temp_allocator)
	if !testing.expect(t, err1 == nil) do return
	defer os.remove_all(ws_root)

	ext_root, err2 := os.make_directory_temp("", "ols-ws-col-ext-*", context.temp_allocator)
	if !testing.expect(t, err2 == nil) do return
	defer os.remove_all(ext_root)

	// Workspace-contained collection with good, hidden, and ignored packages.
	ws_col, _ := filepath.join({ws_root, "rt"}, context.temp_allocator)
	ws_good, _ := filepath.join({ws_col, "good_sub"}, context.temp_allocator)
	ws_hidden, _ := filepath.join({ws_col, ".hidden_sub"}, context.temp_allocator)
	ws_ignored, _ := filepath.join({ws_col, "ignored_sub"}, context.temp_allocator)
	cache_file, _ := filepath.join({ws_root, "col-v2.bin"}, context.temp_allocator)
	if !testing.expect(t, os.make_directory_all(ws_good) == nil) do return
	if !testing.expect(t, os.make_directory_all(ws_hidden) == nil) do return
	if !testing.expect(t, os.make_directory_all(ws_ignored) == nil) do return

	ws_good_file, _ := filepath.join({ws_good, "a.odin"}, context.temp_allocator)
	ws_hidden_file, _ := filepath.join({ws_hidden, "b.odin"}, context.temp_allocator)
	ws_ignored_file, _ := filepath.join({ws_ignored, "c.odin"}, context.temp_allocator)
	testing.expect(t, os.write_entire_file(ws_good_file, "package good_sub\nGood_A :: proc() {}\n") == nil)
	testing.expect(t, os.write_entire_file(ws_hidden_file, "package hidden_sub\nHidden_B :: proc() {}\n") == nil)
	testing.expect(t, os.write_entire_file(ws_ignored_file, "#+ignore\npackage ignored_sub\nIgnored_C :: proc() {}\n") == nil)

	// External collection outside workspace root with good, hidden, and excluded packages.
	ext_good, _ := filepath.join({ext_root, "ext_pkg"}, context.temp_allocator)
	ext_hidden, _ := filepath.join({ext_root, ".ext_hidden"}, context.temp_allocator)
	ext_excluded, _ := filepath.join({ext_root, "ext_excluded"}, context.temp_allocator)
	if !testing.expect(t, os.make_directory_all(ext_good) == nil) do return
	if !testing.expect(t, os.make_directory_all(ext_hidden) == nil) do return
	if !testing.expect(t, os.make_directory_all(ext_excluded) == nil) do return

	ext_good_file, _ := filepath.join({ext_good, "x.odin"}, context.temp_allocator)
	ext_hidden_file, _ := filepath.join({ext_hidden, "y.odin"}, context.temp_allocator)
	ext_excluded_file, _ := filepath.join({ext_excluded, "z.odin"}, context.temp_allocator)
	testing.expect(t, os.write_entire_file(ext_good_file, "package ext_pkg\nExt_X :: proc() {}\n") == nil)
	testing.expect(t, os.write_entire_file(ext_hidden_file, "package ext_hidden\nExt_Y :: proc() {}\n") == nil)
	testing.expect(t, os.write_entire_file(ext_excluded_file, "package ext_excluded\nExt_Z :: proc() {}\n") == nil)

	old_folders := common.config.workspace_folders
	old_collections := common.config.collections
	old_exclude := common.config.profile.exclude_path
	old_cache_override := server.workspace_index.cache_path_override

	common.config.workspace_folders = make([dynamic]common.WorkspaceFolder, context.temp_allocator)
	append(&common.config.workspace_folders, common.WorkspaceFolder{uri = common.create_uri(ws_root, context.temp_allocator).uri})
	ws_col_owned := strings.clone(ws_col, context.allocator)
	ext_col_owned := strings.clone(ext_root, context.allocator)
	defer delete(ws_col_owned, context.allocator)
	defer delete(ext_col_owned, context.allocator)
	common.config.collections = make(map[string]string, context.temp_allocator)
	common.config.collections["ws_col"] = ws_col_owned
	common.config.collections["ext_col"] = ext_col_owned
	common.config.profile.exclude_path = make([dynamic]string, context.temp_allocator)
	norm_ext_excluded := server.workspace_index_normalize_path(ext_excluded)
	append(&common.config.profile.exclude_path, strings.concatenate({norm_ext_excluded, "/**"}, context.temp_allocator))
	server.workspace_index.cache_path_override = cache_file
	defer {
		server.workspace_index_shutdown()
		server.clear_all_package_aliases()
		server.workspace_index.cache_path_override = old_cache_override
		common.config.workspace_folders = old_folders
		common.config.collections = old_collections
		common.config.profile.exclude_path = old_exclude
	}

	// Cold build.
	server.workspace_index_start_background(&common.config, nil)
	if !wait_for_workspace_index_ready(t) do return
	server.flush_pending_package_aliases()

	ws_aliases, ws_ok := server.build_cache.pkg_aliases["ws_col"]
	testing.expect(t, ws_ok)
	testing.expect(t, slice_contains_string(ws_aliases[:], "good_sub"))
	testing.expect(t, !slice_contains_string(ws_aliases[:], ".hidden_sub"))
	testing.expect(t, !slice_contains_string(ws_aliases[:], "ignored_sub"))

	ext_aliases, ext_ok := server.build_cache.pkg_aliases["ext_col"]
	testing.expect(t, ext_ok)
	testing.expect(t, slice_contains_string(ext_aliases[:], "ext_pkg"))
	testing.expect(t, !slice_contains_string(ext_aliases[:], ".ext_hidden"))
	testing.expect(t, !slice_contains_string(ext_aliases[:], "ext_excluded"))

	// Verify OLSI v2 header.
	cache_bytes, read_err := os.read_entire_file(cache_file, context.temp_allocator)
	if !testing.expect(t, read_err == nil && len(cache_bytes) >= 8) do return
	testing.expect_value(t, string(cache_bytes[:4]), "OLSI")
	version := u32(cache_bytes[4]) | (u32(cache_bytes[5]) << 8) | (u32(cache_bytes[6]) << 16) | (u32(cache_bytes[7]) << 24)
	testing.expect_value(t, version, u32(2))

	fi_v1, stat_err1 := os.stat(cache_file, context.temp_allocator)
	if !testing.expect(t, stat_err1 == nil) do return
	server.workspace_index_shutdown()
	server.clear_all_package_aliases()

	// Add a nested package inside ext_pkg without changing ext_root's mtime.
	ext_nested, _ := filepath.join({ext_good, "nested"}, context.temp_allocator)
	if !testing.expect(t, os.make_directory(ext_nested) == nil) do return
	ext_nested_file, _ := filepath.join({ext_nested, "n.odin"}, context.temp_allocator)
	testing.expect(t, os.write_entire_file(ext_nested_file, "package nested\nExt_N :: proc() {}\n") == nil)
	time.sleep(20 * time.Millisecond)

	// Warm start should reuse cached ext_col aliases and skip cache rewrite.
	server.workspace_index_start_background(&common.config, nil)
	if !wait_for_workspace_index_ready(t) do return
	server.flush_pending_package_aliases()

	fi_v2, stat_err2 := os.stat(cache_file, context.temp_allocator)
	if !testing.expect(t, stat_err2 == nil) do return
	testing.expect_value(t, time.to_unix_nanoseconds(fi_v2.modification_time), time.to_unix_nanoseconds(fi_v1.modification_time))

	ext_cached, ext_cached_ok := server.build_cache.pkg_aliases["ext_col"]
	testing.expect(t, ext_cached_ok)
	testing.expect(t, slice_contains_string(ext_cached[:], "ext_pkg"))
	testing.expect(t, !slice_contains_string(ext_cached[:], "ext_pkg/nested"))

	server.workspace_index_shutdown()
	server.clear_all_package_aliases()

	// Change ext_root's mtime by adding a new top-level package.
	time.sleep(20 * time.Millisecond)
	ext_new_top, _ := filepath.join({ext_root, "new_top"}, context.temp_allocator)
	if !testing.expect(t, os.make_directory(ext_new_top) == nil) do return
	ext_new_top_file, _ := filepath.join({ext_new_top, "t.odin"}, context.temp_allocator)
	testing.expect(t, os.write_entire_file(ext_new_top_file, "package new_top\nExt_T :: proc() {}\n") == nil)

	server.workspace_index_start_background(&common.config, nil)
	if !wait_for_workspace_index_ready(t) do return
	server.flush_pending_package_aliases()

	ext_rebuilt, ext_rebuilt_ok := server.build_cache.pkg_aliases["ext_col"]
	testing.expect(t, ext_rebuilt_ok)
	testing.expect(t, slice_contains_string(ext_rebuilt[:], "ext_pkg"))
	testing.expect(t, slice_contains_string(ext_rebuilt[:], "ext_pkg/nested"))
	testing.expect(t, slice_contains_string(ext_rebuilt[:], "new_top"))

	fi_v3, stat_err3 := os.stat(cache_file, context.temp_allocator)
	if !testing.expect(t, stat_err3 == nil) do return
	testing.expect(t, time.to_unix_nanoseconds(fi_v3.modification_time) != time.to_unix_nanoseconds(fi_v1.modification_time))
}
