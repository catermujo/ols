package tests

import "core:mem/virtual"
import "core:odin/ast"
import "core:odin/parser"
import "core:testing"

import "src:common"
import "src:server"

@(private = "file")
make_parsed_doc :: proc(src: string, arena: ^virtual.Arena) -> (server.Document, bool) {
	if err := virtual.arena_init_growing(arena); err != nil {
		return {}, false
	}
	prev_alloc := context.allocator
	context.allocator = virtual.arena_allocator(arena)
	defer context.allocator = prev_alloc

	uri := common.create_uri("/tmp/folding_test/main.odin", context.allocator)
	pkg := new(ast.Package)
	pkg.kind = .Normal
	pkg.fullpath = "/tmp/folding_test"
	pkg.name = "folding_test"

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
has_folding_range :: proc(
	ranges: []server.FoldingRange,
	start_line: int,
	end_line: int,
	kind: Maybe(string) = nil,
) -> bool {
	for r in ranges {
		if r.startLine == start_line && r.endLine == end_line && r.kind == kind {
			return true
		}
	}
	return false
}

@(test)
folding_range_imports_comments_regions_and_blocks :: proc(t: ^testing.T) {
	src := `package test

import "core:fmt"
import "core:os"
import "core:strings"

// Header line 1
// Header line 2
// Header line 3

/*
Multi-line
block comment
*/

// #region Helpers
Foo :: struct {
	a: int,
	b: int,
}

Bar :: enum {
	One,
	Two,
}

Baz :: union {
	int,
	string,
}

run :: proc(x: int) {
	switch x {
	case 1:
		fmt.println("one")
		fmt.println("done")
	case:
		fmt.println("other")
	}
}
// #endregion
`
	arena: virtual.Arena
	doc, parsed := make_parsed_doc(src, &arena)
	defer virtual.arena_destroy(&arena)
	if !testing.expect(t, parsed) do return

	ranges, ok := server.get_folding_ranges(&doc, context.temp_allocator)
	testing.expect(t, ok)

	// Consecutive import declarations (lines 2..4).
	testing.expectf(t, has_folding_range(ranges, 2, 4, "imports"), "missing imports fold in %v", ranges)

	// Consecutive // comment block (lines 6..8).
	testing.expectf(t, has_folding_range(ranges, 6, 8, "comment"), "missing line comment fold in %v", ranges)

	// Multi-line /* ... */ comment (lines 10..13).
	testing.expectf(t, has_folding_range(ranges, 10, 13, "comment"), "missing block comment fold in %v", ranges)

	// #region ... #endregion (lines 15..40).
	testing.expectf(t, has_folding_range(ranges, 15, 40, "region"), "missing region fold in %v", ranges)

	// Struct, enum, union, proc, switch, case clauses.
	testing.expectf(t, has_folding_range(ranges, 16, 19), "missing struct fold in %v", ranges)
	testing.expectf(t, has_folding_range(ranges, 21, 24), "missing enum fold in %v", ranges)
	testing.expectf(t, has_folding_range(ranges, 26, 29), "missing union fold in %v", ranges)
	testing.expectf(t, has_folding_range(ranges, 31, 39), "missing proc fold in %v", ranges)
	testing.expectf(t, has_folding_range(ranges, 32, 38), "missing switch fold in %v", ranges)
	testing.expectf(t, has_folding_range(ranges, 33, 35), "missing case 1 fold in %v", ranges)
	testing.expectf(t, has_folding_range(ranges, 36, 37), "missing default case fold in %v", ranges)

	// Every emitted folding range must strictly span multiple lines and be sorted.
	for r, i in ranges {
		testing.expect(t, r.startLine >= 0)
		testing.expect(t, r.endLine > r.startLine)
		if i > 0 {
			prev := ranges[i - 1]
			testing.expect(
				t,
				prev.startLine < r.startLine ||
					(prev.startLine == r.startLine && prev.endLine >= r.endLine),
			)
		}
	}
}

@(test)
folding_range_deduplicates_and_skips_single_line :: proc(t: ^testing.T) {
	src := `package test

import "core:fmt"

// single comment

OneLine :: struct { a: int }
one_proc :: proc() { fmt.println("hi") }

multi_proc :: proc() {
	when true {
		fmt.println("a")
	}
}
`
	arena: virtual.Arena
	doc, parsed := make_parsed_doc(src, &arena)
	defer virtual.arena_destroy(&arena)
	if !testing.expect(t, parsed) do return

	ranges, ok := server.get_folding_ranges(&doc, context.temp_allocator)
	testing.expect(t, ok)

	// Single import, single comment, single-line struct/proc must not emit folds.
	testing.expect(t, !has_folding_range(ranges, 2, 2, "imports"))
	testing.expect(t, !has_folding_range(ranges, 4, 4, "comment"))
	testing.expect(t, !has_folding_range(ranges, 6, 6))
	testing.expect(t, !has_folding_range(ranges, 7, 7))

	// Multi-line proc and when block should fold.
	testing.expectf(t, has_folding_range(ranges, 9, 13), "missing multi_proc fold in %v", ranges)
	testing.expectf(t, has_folding_range(ranges, 10, 12), "missing when fold in %v", ranges)

	// No duplicate (startLine, endLine, kind) entries.
	for i in 1 ..< len(ranges) {
		prev := ranges[i - 1]
		curr := ranges[i]
		testing.expect(
			t,
			!(prev.startLine == curr.startLine && prev.endLine == curr.endLine && prev.kind == curr.kind),
		)
	}
}
