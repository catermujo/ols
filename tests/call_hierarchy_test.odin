package tests

import "base:runtime"

import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:testing"

import "src:common"
import "src:server"

@(private = "file")
find_outgoing_by_name :: proc(
	calls: []server.CallHierarchyOutgoingCall,
	name: string,
) -> (
	server.CallHierarchyOutgoingCall,
	bool,
) {
	for call in calls {
		if call.to.name == name {
			return call, true
		}
	}
	return {}, false
}

@(private = "file")
find_incoming_by_name :: proc(
	calls: []server.CallHierarchyIncomingCall,
	name: string,
) -> (
	server.CallHierarchyIncomingCall,
	bool,
) {
	for call in calls {
		if call.from.name == name {
			return call, true
		}
	}
	return {}, false
}

@(test)
call_hierarchy_prepare_and_same_file_calls :: proc(t: ^testing.T) {
	sync.guard(&when_docs_global_test_mutex)
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc

	root, err := os.make_directory_temp("", "ols-ch-same-*", context.temp_allocator)
	if !testing.expect(t, err == nil) do return
	defer os.remove_all(root)

	main_src := `package chsame

leaf :: proc(x: int) -> int {
	return x + 1
}

helper :: proc() -> int {
	a := leaf(1)
	b := leaf(a)
	return b
}

other :: proc() {
	_ = leaf(9)
	_ = helper()
}

NOT_A_PROC :: 42
`
	main_path, _ := filepath.join({root, "main.odin"}, context.temp_allocator)
	if !testing.expect(t, os.write_entire_file(main_path, main_src) == nil) do return

	old_folders := common.config.workspace_folders
	old_collections := common.config.collections
	old_documents := server.document_storage.documents
	old_free_allocators := server.document_storage.free_allocators
	common.config.workspace_folders = make([dynamic]common.WorkspaceFolder, context.temp_allocator)
	append(&common.config.workspace_folders, common.WorkspaceFolder{uri = common.create_uri(root, context.temp_allocator).uri})
	common.config.collections = make(map[string]string, context.temp_allocator)
	server.document_storage.documents = make(map[string]server.Document)
	server.document_storage.free_allocators = nil
	defer {
		server.document_storage_shutdown()
		server.free_index()
		server.document_storage.documents = old_documents
		server.document_storage.free_allocators = old_free_allocators
		common.config.workspace_folders = old_folders
		common.config.collections = old_collections
	}

	builtin_path := server.get_builtin_path()
	server.setup_index(builtin_path)
	delete(builtin_path)

	main_uri := common.create_uri(main_path, context.temp_allocator)
	if !testing.expect(t, server.document_open(main_uri.uri, strings.clone(main_src), &common.config, nil) == .None) do return

	doc := server.document_get(main_uri.uri)
	if !testing.expect(t, doc != nil) do return
	defer server.document_release(doc)

	// Prepare on definition site (`leaf`).
	def_items, def_ok := server.prepare_call_hierarchy(
		doc,
		{line = 2, character = 1},
		&common.config,
		context.temp_allocator,
	)
	testing.expect(t, def_ok)
	if !testing.expect_value(t, len(def_items), 1) do return
	testing.expect_value(t, def_items[0].name, "leaf")
	testing.expect_value(t, def_items[0].kind, server.SymbolKind.Function)
	testing.expect_value(
		t,
		def_items[0].selectionRange,
		common.Range{start = {line = 2, character = 0}, end = {line = 2, character = 4}},
	)

	// Prepare on call site (`leaf` inside `helper`).
	call_items, call_ok := server.prepare_call_hierarchy(
		doc,
		{line = 7, character = 7},
		&common.config,
		context.temp_allocator,
	)
	testing.expect(t, call_ok)
	if !testing.expect_value(t, len(call_items), 1) do return
	testing.expect_value(t, call_items[0].name, "leaf")
	testing.expect_value(t, call_items[0].selectionRange, def_items[0].selectionRange)

	// Non-proc symbol returns false.
	_, bad_ok := server.prepare_call_hierarchy(
		doc,
		{line = 17, character = 2},
		&common.config,
		context.temp_allocator,
	)
	testing.expect(t, !bad_ok)

	// Prepare on `helper` and check outgoingCalls (grouped `fromRanges` for `leaf`).
	helper_items, helper_ok := server.prepare_call_hierarchy(
		doc,
		{line = 6, character = 2},
		&common.config,
		context.temp_allocator,
	)
	testing.expect(t, helper_ok)
	if !testing.expect_value(t, len(helper_items), 1) do return

	outgoing, out_ok := server.get_call_hierarchy_outgoing_calls(
		helper_items[0],
		&common.config,
		context.temp_allocator,
	)
	testing.expect(t, out_ok)
	leaf_out, found_leaf := find_outgoing_by_name(outgoing, "leaf")
	testing.expectf(t, found_leaf, "expected leaf in outgoing calls: %v", outgoing)
	testing.expect_value(t, len(leaf_out.fromRanges), 2)

	// Check incomingCalls for `leaf` across `helper` (2 sites) and `other` (1 site).
	incoming, in_ok := server.get_call_hierarchy_incoming_calls(
		def_items[0],
		&common.config,
		context.temp_allocator,
	)
	testing.expect(t, in_ok)
	helper_in, found_helper_in := find_incoming_by_name(incoming, "helper")
	other_in, found_other_in := find_incoming_by_name(incoming, "other")
	testing.expectf(t, found_helper_in, "expected helper caller in %v", incoming)
	testing.expectf(t, found_other_in, "expected other caller in %v", incoming)
	testing.expect_value(t, len(helper_in.fromRanges), 2)
	testing.expect_value(t, len(other_in.fromRanges), 1)
}

@(test)
call_hierarchy_cross_package_outgoing_and_cross_file_incoming :: proc(t: ^testing.T) {
	sync.guard(&when_docs_global_test_mutex)
	prev_alloc := context.allocator
	context.allocator = runtime.default_allocator()
	defer context.allocator = prev_alloc

	root, err := os.make_directory_temp("", "ols-ch-cross-*", context.temp_allocator)
	if !testing.expect(t, err == nil) do return
	defer os.remove_all(root)

	app_dir, _ := filepath.join({root, "app"}, context.temp_allocator)
	util_dir, _ := filepath.join({root, "util"}, context.temp_allocator)
	pkg_dir, _ := filepath.join({root, "chpkg"}, context.temp_allocator)
	if !testing.expect(t, os.make_directory(app_dir) == nil) do return
	if !testing.expect(t, os.make_directory(util_dir) == nil) do return
	if !testing.expect(t, os.make_directory(pkg_dir) == nil) do return

	app_src := `package app
import "col:util"

entry :: proc() {
	util.work()
	util.work()
}
`
	util_src := `package util

work :: proc() {
}
`
	callee_src := `package chpkg

target :: proc() {}
`
	caller_src := `package chpkg

invoke :: proc() {
	target()
	target()
}
`
	app_path, _ := filepath.join({app_dir, "main.odin"}, context.temp_allocator)
	util_path, _ := filepath.join({util_dir, "util.odin"}, context.temp_allocator)
	callee_path, _ := filepath.join({pkg_dir, "callee.odin"}, context.temp_allocator)
	caller_path, _ := filepath.join({pkg_dir, "caller.odin"}, context.temp_allocator)

	if !testing.expect(t, os.write_entire_file(app_path, app_src) == nil) do return
	if !testing.expect(t, os.write_entire_file(util_path, util_src) == nil) do return
	if !testing.expect(t, os.write_entire_file(callee_path, callee_src) == nil) do return
	if !testing.expect(t, os.write_entire_file(caller_path, caller_src) == nil) do return

	col_root := strings.clone(root)
	old_folders := common.config.workspace_folders
	old_collections := common.config.collections
	old_documents := server.document_storage.documents
	old_free_allocators := server.document_storage.free_allocators
	common.config.workspace_folders = make([dynamic]common.WorkspaceFolder, context.temp_allocator)
	append(&common.config.workspace_folders, common.WorkspaceFolder{uri = common.create_uri(root, context.temp_allocator).uri})
	common.config.collections = make(map[string]string, context.temp_allocator)
	common.config.collections["col"] = col_root
	server.document_storage.documents = make(map[string]server.Document)
	server.document_storage.free_allocators = nil
	defer {
		server.document_storage_shutdown()
		server.free_index()
		server.document_storage.documents = old_documents
		server.document_storage.free_allocators = old_free_allocators
		common.config.workspace_folders = old_folders
		common.config.collections = old_collections
		delete(col_root)
	}

	builtin_path := server.get_builtin_path()
	server.setup_index(builtin_path)
	delete(builtin_path)

	util_uri := common.create_uri(util_path, context.temp_allocator)
	app_uri := common.create_uri(app_path, context.temp_allocator)
	callee_uri := common.create_uri(callee_path, context.temp_allocator)

	if !testing.expect(t, server.document_open(util_uri.uri, strings.clone(util_src), &common.config, nil) == .None) do return
	if !testing.expect(t, server.document_open(app_uri.uri, strings.clone(app_src), &common.config, nil) == .None) do return
	if !testing.expect(t, server.document_open(callee_uri.uri, strings.clone(callee_src), &common.config, nil) == .None) do return

	app_doc := server.document_get(app_uri.uri)
	if !testing.expect(t, app_doc != nil) do return
	defer server.document_release(app_doc)

	entry_items, entry_ok := server.prepare_call_hierarchy(
		app_doc,
		{line = 3, character = 1},
		&common.config,
		context.temp_allocator,
	)
	testing.expect(t, entry_ok)
	if !testing.expect_value(t, len(entry_items), 1) do return

	outgoing, out_ok := server.get_call_hierarchy_outgoing_calls(
		entry_items[0],
		&common.config,
		context.temp_allocator,
	)
	testing.expect(t, out_ok)
	work_out, found_work := find_outgoing_by_name(outgoing, "work")
	testing.expectf(t, found_work, "expected cross-package util.work in %v", outgoing)
	testing.expect_value(t, len(work_out.fromRanges), 2)
	testing.expect(t, strings.contains(work_out.to.uri, "util.odin"))

	callee_doc := server.document_get(callee_uri.uri)
	if !testing.expect(t, callee_doc != nil) do return
	defer server.document_release(callee_doc)

	target_items, target_ok := server.prepare_call_hierarchy(
		callee_doc,
		{line = 2, character = 1},
		&common.config,
		context.temp_allocator,
	)
	testing.expect(t, target_ok)
	if !testing.expect_value(t, len(target_items), 1) do return

	incoming, in_ok := server.get_call_hierarchy_incoming_calls(
		target_items[0],
		&common.config,
		context.temp_allocator,
	)
	testing.expect(t, in_ok)
	invoke_in, found_invoke := find_incoming_by_name(incoming, "invoke")
	testing.expectf(t, found_invoke, "expected cross-file caller invoke in %v", incoming)
	testing.expect_value(t, len(invoke_in.fromRanges), 2)
	testing.expect(t, strings.contains(invoke_in.from.uri, "caller.odin"))
}
