package tests

import "core:mem/virtual"
import "core:odin/ast"
import "core:odin/parser"
import "core:testing"

import "src:common"
import "src:server"

@(private = "file")
make_selection_doc :: proc(src: string, arena: ^virtual.Arena) -> (server.Document, bool) {
	if err := virtual.arena_init_growing(arena); err != nil {
		return {}, false
	}
	prev_alloc := context.allocator
	context.allocator = virtual.arena_allocator(arena)
	defer context.allocator = prev_alloc

	uri := common.create_uri("/tmp/selection_test/main.odin", context.allocator)
	pkg := new(ast.Package)
	pkg.kind = .Normal
	pkg.fullpath = "/tmp/selection_test"
	pkg.name = "selection_test"

	file := ast.File {
		fullpath = uri.path,
		src      = src,
		pkg      = pkg,
	}
	p := parser.Parser {
		flags = {.Optional_Semicolons},
	}
	if !server.parse_file(&p, &file, context.allocator) || file.syntax_error_count > 0 {
		return {}, false
	}

	return server.Document {
		uri          = uri,
		fullpath     = uri.path,
		text         = transmute([]u8)src,
		used_text    = len(src),
		ast          = file,
		package_name = pkg.fullpath,
	}, true
}

@(private = "file")
selection_pos_leq :: proc(a, b: common.Position) -> bool {
	if a.line != b.line {
		return a.line < b.line
	}
	return a.character <= b.character
}

@(private = "file")
selection_range_contains :: proc(outer, inner: common.Range) -> bool {
	return selection_pos_leq(outer.start, inner.start) && selection_pos_leq(inner.end, outer.end)
}

@(private = "file")
collect_chain :: proc(root: server.SelectionRange) -> [dynamic]common.Range {
	out := make([dynamic]common.Range, 0, 16, context.temp_allocator)
	append(&out, root.range)
	curr := root.parent
	for curr != nil {
		append(&out, curr.range)
		curr = curr.parent
	}
	return out
}

@(test)
selection_range_nested_expansion_and_multi_cursor :: proc(t: ^testing.T) {
	src := `package test

Pkg :: struct {
	helper: proc(x: int),
}

main :: proc() {
	pkg: Pkg
	pkg.helper(42)
}
`
	arena: virtual.Arena
	doc, parsed := make_selection_doc(src, &arena)
	defer virtual.arena_destroy(&arena)
	if !testing.expect(t, parsed) do return

	positions := []common.Position {
		// Inside `helper` in `pkg.helper(42)` (line 8, col 6).
		{line = 8, character = 6},
		// Whitespace outside any decl (line 1, col 0).
		{line = 1, character = 0},
		// Out of bounds position.
		{line = 999, character = 0},
	}

	results, ok := server.get_selection_ranges(&doc, positions, context.temp_allocator)
	testing.expect(t, ok)
	testing.expect_value(t, len(results), len(positions))

	// First cursor: ident -> selector -> call -> block -> proc -> decl -> file.
	chain := collect_chain(results[0])
	testing.expectf(t, len(chain) >= 6, "expected deep expansion chain, got %v", chain)

	// Innermost range should be `helper` on line 8, columns 5..11.
	testing.expect_value(t, chain[0], common.Range{start = {line = 8, character = 5}, end = {line = 8, character = 11}})

	// Must contain selector `pkg.helper` (line 8, 1..11) and call `pkg.helper(42)` (line 8, 1..15).
	found_selector := false
	found_call := false
	for r in chain {
		if r == (common.Range{start = {line = 8, character = 1}, end = {line = 8, character = 11}}) {
			found_selector = true
		}
		if r == (common.Range{start = {line = 8, character = 1}, end = {line = 8, character = 15}}) {
			found_call = true
		}
	}
	testing.expectf(t, found_selector, "missing selector range in %v", chain)
	testing.expectf(t, found_call, "missing call range in %v", chain)

	// Strict nesting and no duplicates along the parent chain.
	for i in 1 ..< len(chain) {
		inner := chain[i - 1]
		outer := chain[i]
		testing.expectf(t, inner != outer, "duplicate range %v in %v", inner, chain)
		testing.expectf(
			t,
			selection_range_contains(outer, inner),
			"outer %v does not contain inner %v",
			outer,
			inner,
		)
	}

	// Whitespace and out-of-bounds cursors return the file range without crashing.
	testing.expect_value(t, results[1].range.start, common.Position{line = 0, character = 0})
	testing.expect(t, results[1].parent == nil)
	testing.expect_value(t, results[2].range.start, common.Position{line = 0, character = 0})
	testing.expect(t, results[2].parent == nil)
}
