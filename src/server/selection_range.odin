package server

import "core:odin/ast"

import "src:common"
import "src:spall"

get_selection_ranges :: proc(
	document: ^Document,
	positions: []common.Position,
	allocator := context.temp_allocator,
) -> (
	[]SelectionRange,
	bool,
) {
	if document == nil {
		return nil, false
	}

	spall.trace(#procedure, document.fullpath)

	text := document.text[:document.used_text]
	src := string(text)
	file_range := selection_file_range(text)

	results := make([]SelectionRange, len(positions), allocator)
	chain := make([dynamic]^ast.Node, 0, 16, context.temp_allocator)
	ranges := make([dynamic]common.Range, 0, 16, context.temp_allocator)

	for position, i in positions {
		clear(&chain)
		clear(&ranges)

		append(&ranges, file_range)

		if offset, ok := common.get_absolute_position(position, text); ok && offset >= 0 && offset <= len(text) {
			collect_enclosing_nodes(document.ast.decls[:], offset, &chain)
			for node in chain {
				if node == nil || node.pos.line <= 0 || node.end.line <= 0 || node.end.offset <= node.pos.offset {
					continue
				}
				r := common.get_token_range(node^, src)
				if !selection_range_valid(r) {
					continue
				}
				append(&ranges, r)
			}
		}

		results[i] = build_selection_range_chain(ranges[:], allocator)
	}

	return results, true
}

@(private = "file")
selection_file_range :: proc(text: []u8) -> common.Range {
	if len(text) == 0 {
		return common.Range{}
	}
	max_line := max(count_source_lines(text) - 1, 0)
	end_char := 0
	if limit, ok := get_line_character_limit(text, max_line); ok {
		end_char = limit
	}
	return common.Range {
		start = {line = 0, character = 0},
		end   = {line = max_line, character = end_char},
	}
}

@(private = "file")
selection_range_valid :: proc(r: common.Range) -> bool {
	if r.start.line < 0 || r.start.character < 0 || r.end.line < 0 || r.end.character < 0 {
		return false
	}
	if r.end.line < r.start.line {
		return false
	}
	if r.end.line == r.start.line && r.end.character < r.start.character {
		return false
	}
	return true
}

@(private = "file")
selection_position_leq :: proc(a, b: common.Position) -> bool {
	if a.line != b.line {
		return a.line < b.line
	}
	return a.character <= b.character
}

@(private = "file")
selection_range_contains :: proc(outer, inner: common.Range) -> bool {
	return selection_position_leq(outer.start, inner.start) && selection_position_leq(inner.end, outer.end)
}

@(private = "file")
build_selection_range_chain :: proc(ranges: []common.Range, allocator := context.temp_allocator) -> SelectionRange {
	if len(ranges) == 0 {
		return SelectionRange{}
	}

	// Build outward-to-inward so every parent strictly contains its child (LSP invariant).
	current := SelectionRange {
		range  = ranges[0],
		parent = nil,
	}

	for r in ranges[1:] {
		if r == current.range {
			continue
		}
		if !selection_range_contains(current.range, r) {
			continue
		}
		parent_ptr := new(SelectionRange, allocator)
		parent_ptr^ = current
		current = SelectionRange {
			range  = r,
			parent = parent_ptr,
		}
	}

	return current
}

@(private = "file")
SelectionVisitorData :: struct {
	offset: int,
	stack:  [dynamic]^ast.Node,
	best:   ^[dynamic]^ast.Node,
}

@(private = "file")
node_has_outer_children :: proc(node: ^ast.Node) -> bool {
	if node == nil {
		return false
	}
	#partial switch n in node.derived {
	case ^ast.Value_Decl:
		return n.docs != nil || len(n.attributes) > 0 || n.comment != nil
	case ^ast.Foreign_Block_Decl:
		return n.docs != nil || len(n.attributes) > 0
	case ^ast.Foreign_Import_Decl:
		return n.docs != nil || len(n.attributes) > 0 || n.comment != nil
	case ^ast.Import_Decl:
		return n.docs != nil || n.comment != nil
	case ^ast.Package_Decl:
		return n.docs != nil || n.comment != nil
	case ^ast.Field:
		return n.docs != nil || n.comment != nil
	}
	return false
}

@(private = "file")
collect_enclosing_nodes :: proc(decls: []^ast.Stmt, offset: int, out: ^[dynamic]^ast.Node) {
	data := SelectionVisitorData {
		offset = offset,
		stack  = make([dynamic]^ast.Node, 0, 16, context.temp_allocator),
		best   = out,
	}
	visitor := ast.Visitor {
		visit = selection_range_visit,
		data  = &data,
	}
	for decl in decls {
		if decl == nil {
			continue
		}
		if position_in_node(decl, offset) || node_has_outer_children(decl) {
			ast.walk(&visitor, decl)
		}
	}
}

@(private = "file")
selection_range_visit :: proc(visitor: ^ast.Visitor, node: ^ast.Node) -> ^ast.Visitor {
	data := cast(^SelectionVisitorData)visitor.data
	if node == nil {
		if len(data.stack) > 0 {
			pop(&data.stack)
		}
		return nil
	}

	contains := position_in_node(node, data.offset)
	if !contains && !node_has_outer_children(node) {
		return nil
	}

	append(&data.stack, node)
	if contains && len(data.stack) > len(data.best^) {
		clear(data.best)
		for n in data.stack {
			if position_in_node(n, data.offset) {
				append(data.best, n)
			}
		}
	}

	return visitor
}
