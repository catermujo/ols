package server

import "core:odin/ast"
import "core:odin/tokenizer"
import "core:slice"
import "core:strings"

import "src:spall"

get_folding_ranges :: proc(
	document: ^Document,
	allocator := context.temp_allocator,
) -> (
	[]FoldingRange,
	bool,
) {
	if document == nil {
		return nil, false
	}

	spall.trace(#procedure, document.fullpath)

	ranges := make([dynamic]FoldingRange, 0, 32, context.temp_allocator)

	collect_import_folding_ranges(document.ast.decls[:], &ranges)
	collect_comment_folding_ranges(document.ast.comments[:], &ranges)
	collect_ast_folding_ranges(document.ast.decls[:], &ranges)

	if len(ranges) == 0 {
		return make([]FoldingRange, 0, allocator), true
	}

	slice.sort_by(ranges[:], proc(a, b: FoldingRange) -> bool {
		if a.startLine != b.startLine {
			return a.startLine < b.startLine
		}
		if a.endLine != b.endLine {
			return a.endLine > b.endLine
		}
		ak := a.kind.? or_else ""
		bk := b.kind.? or_else ""
		return ak < bk
	})

	deduped := make([dynamic]FoldingRange, 0, len(ranges), context.temp_allocator)
	for r in ranges {
		if len(deduped) > 0 {
			prev := deduped[len(deduped) - 1]
			if prev.startLine == r.startLine && prev.endLine == r.endLine && prev.kind == r.kind {
				continue
			}
		}
		append(&deduped, r)
	}

	result := make([]FoldingRange, len(deduped), allocator)
	copy(result, deduped[:])
	return result, true
}

@(private = "file")
collect_import_folding_ranges :: proc(decls: []^ast.Stmt, ranges: ^[dynamic]FoldingRange) {
	group_start := -1
	group_end := -1

	flush_import_group :: proc(group_start, group_end: ^int, ranges: ^[dynamic]FoldingRange) {
		if group_start^ >= 0 && group_end^ > group_start^ {
			append(
				ranges,
				FoldingRange{startLine = group_start^, endLine = group_end^, kind = "imports"},
			)
		}
		group_start^ = -1
		group_end^ = -1
	}

	for decl in decls {
		if decl == nil {
			continue
		}
		if imp, ok := decl.derived.(^ast.Import_Decl); ok {
			if imp.pos.line <= 0 || imp.end.line <= 0 {
				continue
			}
			start_line := int(imp.pos.line) - 1
			end_line := int(imp.end.line) - 1
			if group_start < 0 {
				group_start = start_line
				group_end = end_line
			} else {
				if end_line > group_end {
					group_end = end_line
				}
			}
		} else {
			flush_import_group(&group_start, &group_end, ranges)
		}
	}

	flush_import_group(&group_start, &group_end, ranges)
}

@(private = "file")
folding_comment_region_marker :: proc(text: string) -> (is_start: bool, is_end: bool) {
	if !strings.has_prefix(text, "//") {
		return false, false
	}
	trimmed := strings.trim_space(text[2:])
	lower := strings.to_lower(trimmed, context.temp_allocator)
	if strings.has_prefix(lower, "#region") {
		if len(lower) == len("#region") {
			return true, false
		}
		next := lower[len("#region")]
		if next == ' ' || next == '\t' || next == ':' || next == '-' || next == '\r' || next == '\n' {
			return true, false
		}
	}
	if strings.has_prefix(lower, "#endregion") {
		if len(lower) == len("#endregion") {
			return false, true
		}
		next := lower[len("#endregion")]
		if next == ' ' || next == '\t' || next == ':' || next == '-' || next == '\r' || next == '\n' {
			return false, true
		}
	}
	return false, false
}

@(private = "file")
collect_comment_folding_ranges :: proc(
	groups: []^ast.Comment_Group,
	ranges: ^[dynamic]FoldingRange,
) {
	tokens := make([dynamic]tokenizer.Token, 0, len(groups), context.temp_allocator)
	for group in groups {
		if group == nil {
			continue
		}
		for tok in group.list {
			if tok.pos.line > 0 {
				append(&tokens, tok)
			}
		}
	}

	if len(tokens) == 0 {
		return
	}

	slice.sort_by(tokens[:], proc(a, b: tokenizer.Token) -> bool {
		return a.pos.offset < b.pos.offset
	})

	region_stack := make([dynamic]int, 0, 8, context.temp_allocator)
	has_run := false
	run_start := 0
	run_end := 0

	flush_run :: proc(has_run: ^bool, run_start, run_end: int, ranges: ^[dynamic]FoldingRange) {
		if has_run^ && run_end > run_start {
			append(
				ranges,
				FoldingRange{startLine = run_start, endLine = run_end, kind = "comment"},
			)
		}
		has_run^ = false
	}

	for tok in tokens {
		start_line := int(tok.pos.line) - 1
		if strings.has_prefix(tok.text, "/*") {
			flush_run(&has_run, run_start, run_end, ranges)
			end_line := start_line + strings.count(tok.text, "\n")
			if end_line > start_line {
				append(
					ranges,
					FoldingRange{startLine = start_line, endLine = end_line, kind = "comment"},
				)
			}
			continue
		}

		is_region_start, is_region_end := folding_comment_region_marker(tok.text)
		if is_region_start {
			flush_run(&has_run, run_start, run_end, ranges)
			append(&region_stack, start_line)
			continue
		}
		if is_region_end {
			flush_run(&has_run, run_start, run_end, ranges)
			if len(region_stack) > 0 {
				region_start := pop(&region_stack)
				if start_line > region_start {
					append(
						ranges,
						FoldingRange{startLine = region_start, endLine = start_line, kind = "region"},
					)
				}
			}
			continue
		}

		if has_run && start_line == run_end + 1 {
			run_end = start_line
		} else if has_run && start_line == run_end {
			// Same line trailing comment; keep current run intact.
		} else {
			flush_run(&has_run, run_start, run_end, ranges)
			has_run = true
			run_start = start_line
			run_end = start_line
		}
	}

	flush_run(&has_run, run_start, run_end, ranges)
}

@(private = "file")
FoldingVisitorData :: struct {
	ranges: ^[dynamic]FoldingRange,
}

@(private = "file")
collect_ast_folding_ranges :: proc(decls: []^ast.Stmt, ranges: ^[dynamic]FoldingRange) {
	data := FoldingVisitorData {
		ranges = ranges,
	}
	visitor := ast.Visitor {
		visit = folding_range_visit,
		data  = &data,
	}
	for decl in decls {
		if decl != nil {
			ast.walk(&visitor, decl)
		}
	}
}

@(private = "file")
folding_range_visit :: proc(visitor: ^ast.Visitor, node: ^ast.Node) -> ^ast.Visitor {
	if node == nil {
		return nil
	}
	data := cast(^FoldingVisitorData)visitor.data

	start_line := int(node.pos.line) - 1
	end_line := int(node.end.line) - 1

	should_emit := false
	#partial switch n in node.derived {
	case ^ast.Block_Stmt,
	     ^ast.Struct_Type,
	     ^ast.Union_Type,
	     ^ast.Enum_Type,
	     ^ast.Bit_Field_Type,
	     ^ast.Switch_Stmt,
	     ^ast.Type_Switch_Stmt,
	     ^ast.Comp_Lit,
	     ^ast.Proc_Lit,
	     ^ast.When_Stmt,
	     ^ast.With_Stmt,
	     ^ast.Foreign_Block_Decl:
		should_emit = true
	case ^ast.Case_Clause:
		should_emit = true
		if end_line <= start_line && len(n.body) > 0 {
			last := n.body[len(n.body) - 1]
			if last != nil && last.end.line > 0 {
				end_line = int(last.end.line) - 1
			}
		}
	}

	if should_emit && start_line >= 0 && end_line > start_line {
		append(data.ranges, FoldingRange{startLine = start_line, endLine = end_line})
	}

	return visitor
}
