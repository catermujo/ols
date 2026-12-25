package server

import "base:runtime"

import "core:fmt"
import "core:mem/virtual"
import "core:odin/ast"
import "core:odin/parser"
import "core:odin/tokenizer"
import "core:os"
import path "core:path/slashpath"
import "core:slice"
import "core:strings"

import "src:common"
import "src:spall"

prepare_call_hierarchy :: proc(
	document: ^Document,
	position: common.Position,
	config: ^common.Config,
	allocator := context.temp_allocator,
) -> (
	[]CallHierarchyItem,
	bool,
) {
	if document == nil {
		return nil, false
	}

	spall.trace(#procedure, document.fullpath)

	position_context, ok := get_document_position_context(document, position, .Definition)
	if !ok {
		return nil, false
	}

	ast_context := make_ast_context(
		document.ast,
		document.imports,
		document.package_name,
		document.uri.uri,
		document.fullpath,
	)
	ast_context.position_hint = position_context.hint
	ast_context.current_package = ast_context.document_package

	get_globals(document.ast, &ast_context)
	get_locals(&ast_context, &position_context)

	resolved: Symbol
	resolved_ok := false
	fallback_name := ""

	if position_context.selector_expr != nil {
		if position_in_node(position_context.selector, position_context.position) &&
		   position_context.identifier != nil {
			ident := position_context.identifier.derived.(^ast.Ident)
			fallback_name = ident.name
			resolved, resolved_ok = resolve_location_identifier(&ast_context, ident^)
		} else {
			selector, is_sel := position_context.selector_expr.derived.(^ast.Selector_Expr)
			if is_sel && selector.field != nil {
				if field_ident, is_ident := selector.field.derived.(^ast.Ident); is_ident {
					fallback_name = field_ident.name
				}
			}
			resolved, resolved_ok = call_hierarchy_resolve_selector(
				&ast_context,
				position_context.selector_expr,
			)
		}
	} else if position_context.identifier != nil {
		ident := position_context.identifier.derived.(^ast.Ident)
		fallback_name = ident.name
		resolved, resolved_ok = resolve_location_identifier(&ast_context, ident^)
	} else {
		return nil, false
	}

	if !resolved_ok {
		return nil, false
	}

	resolved = call_hierarchy_enrich_symbol(&ast_context, resolved, fallback_name)
	if config != nil && config.enable_definition_skip_aliases {
		resolved = skip_definition_aliases(&ast_context, resolved, resolved.name)
		resolved = call_hierarchy_enrich_symbol(&ast_context, resolved, resolved.name)
	}

	if !call_hierarchy_is_proc_symbol(resolved) {
		return nil, false
	}

	cache := call_hierarchy_doc_cache_make(document)
	defer call_hierarchy_doc_cache_destroy(&cache)

	item := call_hierarchy_item_from_symbol(resolved, &cache, config, allocator)
	items := make([]CallHierarchyItem, 1, allocator)
	items[0] = item
	return items, true
}

get_call_hierarchy_outgoing_calls :: proc(
	item: CallHierarchyItem,
	config: ^common.Config,
	allocator := context.temp_allocator,
) -> (
	[]CallHierarchyOutgoingCall,
	bool,
) {
	if item.uri == "" {
		return nil, false
	}

	spall.trace(#procedure, item.uri)

	cache := call_hierarchy_doc_cache_make(nil)
	defer call_hierarchy_doc_cache_destroy(&cache)

	target_doc, doc_ok := call_hierarchy_doc_cache_get(&cache, item.uri, config)
	if !doc_ok || target_doc == nil {
		return nil, false
	}

	proc_decl, proc_lit, _, found := call_hierarchy_find_proc_decl(
		target_doc,
		item.selectionRange,
		item.name,
	)
	if !found || proc_lit == nil || proc_lit.body == nil {
		return make([]CallHierarchyOutgoingCall, 0, allocator), true
	}

	ast_context := make_ast_context(
		target_doc.ast,
		target_doc.imports,
		target_doc.package_name,
		target_doc.uri.uri,
		target_doc.fullpath,
	)
	ast_context.current_package = ast_context.document_package
	get_globals(target_doc.ast, &ast_context)

	position_context: DocumentPositionContext
	position_context.file = target_doc.ast
	position_context.position = int(proc_lit.body.end.offset)
	position_context.nested_position = int(proc_lit.body.end.offset)
	position_context.function = proc_lit
	position_context.functions = make([dynamic]^ast.Proc_Lit, context.temp_allocator)
	append(&position_context.functions, proc_lit)
	get_locals(&ast_context, &position_context)

	_ = proc_decl

	call_sites := make([dynamic]CallHierarchySite, 0, 16, context.temp_allocator)
	collect_data := CallHierarchyOutgoingVisitorData {
		root_proc = proc_lit,
		sites     = &call_sites,
	}
	visitor := ast.Visitor {
		visit = call_hierarchy_outgoing_visit,
		data  = &collect_data,
	}
	ast.walk(&visitor, proc_lit.body)

	src := string(target_doc.text[:target_doc.used_text])
	groups := make(map[string]CallHierarchyGroup, 16, context.temp_allocator)
	order := make([dynamic]string, 0, 16, context.temp_allocator)

	for site in call_sites {
		if request_is_cancelled() {
			return nil, false
		}
		callee_sym, ok, call_range := call_hierarchy_resolve_call_expr(
			&ast_context,
			site.call_expr,
			src,
			config,
		)
		if !ok || !call_hierarchy_is_proc_symbol(callee_sym) {
			continue
		}

		key := call_hierarchy_group_key(callee_sym.uri, callee_sym.range)
		if existing, exists := &groups[key]; exists {
			call_hierarchy_append_unique_range(&existing.ranges, call_range)
		} else {
			callee_item := call_hierarchy_item_from_symbol(callee_sym, &cache, config, allocator)
			range_list := make([dynamic]common.Range, 0, 4, context.temp_allocator)
			append(&range_list, call_range)
			groups[key] = CallHierarchyGroup {
				item   = callee_item,
				ranges = range_list,
			}
			append(&order, key)
		}
	}

	results := make([]CallHierarchyOutgoingCall, len(order), allocator)
	for key, i in order {
		g := groups[key]
		call_hierarchy_sort_ranges(g.ranges[:])
		from_ranges := make([]common.Range, len(g.ranges), allocator)
		copy(from_ranges, g.ranges[:])
		results[i] = CallHierarchyOutgoingCall {
			to         = g.item,
			fromRanges = from_ranges,
		}
	}

	slice.sort_by(results, proc(a, b: CallHierarchyOutgoingCall) -> bool {
		return call_hierarchy_item_less(a.to, b.to)
	})

	return results, true
}

get_call_hierarchy_incoming_calls :: proc(
	item: CallHierarchyItem,
	config: ^common.Config,
	allocator := context.temp_allocator,
) -> (
	[]CallHierarchyIncomingCall,
	bool,
) {
	if item.uri == "" {
		return nil, false
	}

	spall.trace(#procedure, item.uri)

	if request_is_cancelled() {
		return nil, false
	}

	cache := call_hierarchy_doc_cache_make(nil)
	defer call_hierarchy_doc_cache_destroy(&cache)

	target_doc, doc_ok := call_hierarchy_doc_cache_get(&cache, item.uri, config)
	if !doc_ok || target_doc == nil {
		return nil, false
	}

	refs, refs_ok := get_references(
		target_doc,
		item.selectionRange.start,
		current_file_only = false,
		include_declaration = false,
		config = config,
	)
	if !refs_ok {
		return nil, false
	}

	if request_is_cancelled() {
		return nil, false
	}

	groups := make(map[string]CallHierarchyGroup, 16, context.temp_allocator)
	order := make([dynamic]string, 0, 16, context.temp_allocator)

	for loc in refs {
		if request_is_cancelled() {
			return nil, false
		}

		if strings.equal_fold(loc.uri, item.uri) &&
		   loc.range.start == item.selectionRange.start {
			continue
		}

		ref_doc, ref_ok := call_hierarchy_doc_cache_get(&cache, loc.uri, config)
		if !ref_ok || ref_doc == nil {
			continue
		}

		ref_text := ref_doc.text[:ref_doc.used_text]
		offset, pos_ok := common.get_absolute_position(loc.range.start, ref_text)
		if !pos_ok {
			continue
		}

		caller_decl, caller_proc, caller_name, found := call_hierarchy_find_enclosing_proc(
			ref_doc,
			offset,
		)
		if !found || caller_decl == nil || caller_proc == nil || caller_name == nil {
			continue
		}

		ref_src := string(ref_text)
		sel_range := common.get_token_range(caller_name^, ref_src)
		full_range := common.get_token_range(caller_decl^, ref_src)
		call_hierarchy_ensure_range_contains(&full_range, sel_range)

		// Skip the declaration name itself if references included it.
		if strings.equal_fold(loc.uri, ref_doc.uri.uri) && loc.range.start == sel_range.start {
			continue
		}

		caller_ident_name := ""
		if ident, ok := caller_name.derived.(^ast.Ident); ok {
			caller_ident_name = ident.name
		}
		if caller_ident_name == "" {
			continue
		}

		key := call_hierarchy_group_key(ref_doc.uri.uri, sel_range)
		if existing, exists := &groups[key]; exists {
			call_hierarchy_append_unique_range(&existing.ranges, loc.range)
		} else {
			caller_item := CallHierarchyItem {
				name           = strings.clone(caller_ident_name, allocator),
				kind           = .Function,
				uri            = strings.clone(ref_doc.uri.uri, allocator),
				range          = full_range,
				selectionRange = sel_range,
			}
			range_list := make([dynamic]common.Range, 0, 4, context.temp_allocator)
			append(&range_list, loc.range)
			groups[key] = CallHierarchyGroup {
				item   = caller_item,
				ranges = range_list,
			}
			append(&order, key)
		}
	}

	results := make([]CallHierarchyIncomingCall, len(order), allocator)
	for key, i in order {
		g := groups[key]
		call_hierarchy_sort_ranges(g.ranges[:])
		from_ranges := make([]common.Range, len(g.ranges), allocator)
		copy(from_ranges, g.ranges[:])
		results[i] = CallHierarchyIncomingCall {
			from       = g.item,
			fromRanges = from_ranges,
		}
	}

	slice.sort_by(results, proc(a, b: CallHierarchyIncomingCall) -> bool {
		return call_hierarchy_item_less(a.from, b.from)
	})

	return results, true
}

@(private = "file")
CallHierarchyGroup :: struct {
	item:   CallHierarchyItem,
	ranges: [dynamic]common.Range,
}

@(private = "file")
CallHierarchySite :: struct {
	call_expr: ^ast.Call_Expr,
}

@(private = "file")
CallHierarchyOutgoingVisitorData :: struct {
	root_proc: ^ast.Proc_Lit,
	sites:     ^[dynamic]CallHierarchySite,
}

@(private = "file")
call_hierarchy_outgoing_visit :: proc(visitor: ^ast.Visitor, node: ^ast.Node) -> ^ast.Visitor {
	if node == nil {
		return nil
	}
	data := cast(^CallHierarchyOutgoingVisitorData)visitor.data

	#partial switch n in node.derived {
	case ^ast.Proc_Lit:
		if n != data.root_proc {
			return nil
		}
	case ^ast.Call_Expr:
		append(data.sites, CallHierarchySite{call_expr = n})
	}

	return visitor
}

@(private = "file")
CallHierarchyDocCache :: struct {
	docs:   map[string]^Document,
	arenas: [dynamic]^virtual.Arena,
}

@(private = "file")
call_hierarchy_doc_cache_make :: proc(initial: ^Document) -> CallHierarchyDocCache {
	cache := CallHierarchyDocCache {
		docs   = make(map[string]^Document, 8, context.temp_allocator),
		arenas = make([dynamic]^virtual.Arena, 0, 8, context.temp_allocator),
	}
	if initial != nil && initial.fullpath != "" {
		key := strings.to_lower(reference_normalize_path(initial.fullpath), context.temp_allocator)
		cache.docs[key] = initial
	}
	return cache
}

@(private = "file")
call_hierarchy_doc_cache_destroy :: proc(cache: ^CallHierarchyDocCache) {
	for arena in cache.arenas {
		virtual.arena_destroy(arena)
		free(arena, context.temp_allocator)
	}
}

@(private = "file")
call_hierarchy_doc_cache_get :: proc(
	cache: ^CallHierarchyDocCache,
	uri_string: string,
	config: ^common.Config,
) -> (
	^Document,
	bool,
) {
	parsed_uri, valid := common.parse_uri(uri_string, context.temp_allocator)
	if !valid {
		return nil, false
	}

	normalized := reference_normalize_path(parsed_uri.path)
	key := strings.to_lower(normalized, context.temp_allocator)

	if cached, ok := cache.docs[key]; ok {
		return cached, true
	}

	// Prefer already-open client document so unsaved edits are reflected.
	for _, &open_doc in document_storage.documents {
		if open_doc.client_owned &&
		   strings.equal_fold(reference_normalize_path(open_doc.fullpath), normalized) {
			cache.docs[key] = &open_doc
			return &open_doc, true
		}
	}

	arena := new(virtual.Arena, context.temp_allocator)
	if err := virtual.arena_init_growing(arena); err != nil {
		free(arena, context.temp_allocator)
		return nil, false
	}
	append(&cache.arenas, arena)

	previous_allocator := context.allocator
	context.allocator = virtual.arena_allocator(arena)
	defer context.allocator = previous_allocator

	data, read_err := os.read_entire_file(parsed_uri.path, context.allocator)
	if read_err != nil {
		return nil, false
	}

	doc := new(Document)
	doc.uri = common.create_uri(parsed_uri.path, context.allocator)
	doc.fullpath = doc.uri.path
	doc.text = data
	doc.used_text = len(data)
	doc.package_name = path.dir(doc.uri.path, context.allocator)

	dir_base := path.base(doc.package_name, false, context.temp_allocator)
	pkg := new(ast.Package)
	pkg.kind = .Normal
	pkg.fullpath = doc.fullpath
	pkg.name = strings.clone(dir_base, context.allocator)
	if pkg.name == "runtime" || strings.contains(doc.fullpath, "base/runtime") {
		pkg.kind = .Runtime
	}

	doc.ast = ast.File {
		fullpath = doc.fullpath,
		src      = string(data),
		pkg      = pkg,
	}

	p := parser.Parser {
		flags = {.Optional_Semicolons},
	}
	if !parse_file(&p, &doc.ast, context.allocator) {
		return nil, false
	}

	cfg := config if config != nil else &common.config
	parse_imports(doc, cfg)

	cache.docs[key] = doc
	return doc, true
}

@(private = "file")
call_hierarchy_is_proc_symbol :: proc(symbol: Symbol) -> bool {
	if symbol.type == .Function || symbol.type == .Type_Function {
		return true
	}
	#partial switch _ in symbol.value {
	case SymbolProcedureValue, SymbolProcedureGroupValue:
		return true
	}
	return false
}

@(private = "file")
call_hierarchy_resolve_selector :: proc(
	ast_context: ^AstContext,
	selector_expr: ^ast.Node,
) -> (
	Symbol,
	bool,
) {
	selector: ^ast.Selector_Expr
	if s, ok := selector_expr.derived.(^ast.Selector_Expr); ok {
		selector = s
	} else if sc, ok := selector_expr.derived.(^ast.Selector_Call_Expr); ok {
		s, is_sel := sc.expr.derived.(^ast.Selector_Expr)
		if !is_sel {
			return {}, false
		}
		selector = s
	}

	if selector != nil && selector.field != nil {
		if field_ident, ok := selector.field.derived.(^ast.Ident); ok {
			reset_ast_context(ast_context)
			set_ast_package_set_scoped(ast_context, ast_context.document_package)
			ast_context.use_usings = false
			base_sym, base_ok := resolve_type_expression(ast_context, selector.expr)
			ast_context.use_usings = true
			if base_ok {
				if _, is_pkg := base_sym.value.(SymbolPackageValue); is_pkg {
					if full, found := lookup(field_ident.name, base_sym.pkg, ast_context.fullpath); found {
						return full, true
					}
					return {}, false
				}
			}
		}
	}

	return resolve_location_selector(ast_context, selector_expr)
}

@(private = "file")
call_hierarchy_enrich_symbol :: proc(
	ast_context: ^AstContext,
	symbol: Symbol,
	fallback_name: string,
) -> Symbol {
	res := symbol
	if .Local in res.flags {
		return res
	}
	if res.name == "" {
		res.name = fallback_name
	}
	if res.uri == "" {
		res.uri = ast_context.uri
	}
	if res.pkg == "" {
		res.pkg = ast_context.document_package
	}

	// Indexed lookup gives full type/value/signature metadata when available.
	if res.name != "" && res.pkg != "" && !call_hierarchy_is_proc_symbol(res) {
		if indexed, ok := lookup(res.name, res.pkg, ast_context.fullpath); ok {
			if indexed.name == "" {
				indexed.name = res.name
			}
			if indexed.uri == "" {
				indexed.uri = res.uri
			}
			if indexed.pkg == "" {
				indexed.pkg = res.pkg
			}
			res = indexed
		}
	}

	// Fallback to file globals (handles unsaved / unindexed files).
	if !call_hierarchy_is_proc_symbol(res) &&
	   res.name != "" &&
	   strings.equal_fold(res.pkg, ast_context.document_package) {
		if global, ok := ast_context.globals[res.name]; ok && global.expr != nil {
			#partial switch _ in global.expr.derived {
			case ^ast.Proc_Lit:
				res.type = .Function
				res.range = common.get_token_range(global.name_expr, ast_context.file.src)
				res.uri = ast_context.uri
				res.pkg = ast_context.document_package
				res.value_expr = global.value_expr
				res.type_expr = global.type_expr
			case ^ast.Proc_Group:
				res.type = .Function
				res.value = SymbolProcedureGroupValue{group = global.expr}
				res.range = common.get_token_range(global.name_expr, ast_context.file.src)
				res.uri = ast_context.uri
				res.pkg = ast_context.document_package
				res.value_expr = global.value_expr
				res.type_expr = global.type_expr
			case ^ast.Proc_Type:
				res.type = .Type_Function
				res.range = common.get_token_range(global.name_expr, ast_context.file.src)
				res.uri = ast_context.uri
				res.pkg = ast_context.document_package
				res.value_expr = global.value_expr
				res.type_expr = global.type_expr
			}
		}
	}

	return res
}

@(private = "file")
call_hierarchy_resolve_call_expr :: proc(
	ast_context: ^AstContext,
	call_expr: ^ast.Call_Expr,
	src: string,
	config: ^common.Config,
) -> (
	symbol: Symbol,
	ok: bool,
	call_range: common.Range,
) {
	if call_expr == nil || call_expr.expr == nil {
		return {}, false, {}
	}

	fallback_name := ""
	#partial switch expr in call_expr.expr.derived {
	case ^ast.Ident:
		fallback_name = expr.name
		call_range = common.get_token_range(expr^, src)
		symbol, ok = resolve_location_identifier(ast_context, expr^)
	case ^ast.Selector_Expr:
		if expr.field != nil {
			if field_ident, is_ident := expr.field.derived.(^ast.Ident); is_ident {
				fallback_name = field_ident.name
				call_range = common.get_token_range(field_ident^, src)
			} else {
				call_range = common.get_token_range(expr.field^, src)
			}
		} else {
			call_range = common.get_token_range(expr^, src)
		}
		symbol, ok = call_hierarchy_resolve_selector(ast_context, expr)
	case:
		return {}, false, {}
	}

	if !ok {
		return {}, false, {}
	}

	symbol = call_hierarchy_enrich_symbol(ast_context, symbol, fallback_name)
	if config != nil && config.enable_definition_skip_aliases {
		symbol = skip_definition_aliases(ast_context, symbol, symbol.name)
		symbol = call_hierarchy_enrich_symbol(ast_context, symbol, symbol.name)
	}

	return symbol, true, call_range
}

@(private = "file")
call_hierarchy_item_from_symbol :: proc(
	symbol: Symbol,
	cache: ^CallHierarchyDocCache,
	config: ^common.Config,
	allocator := context.temp_allocator,
) -> CallHierarchyItem {
	sel_range := symbol.range
	full_range := sel_range

	if symbol.uri != "" && !is_builtin_pkg(symbol.pkg) {
		if target_doc, ok := call_hierarchy_doc_cache_get(cache, symbol.uri, config); ok && target_doc != nil {
			if decl, _, _, found := call_hierarchy_find_proc_decl(target_doc, sel_range, symbol.name); found && decl != nil {
				decl_src := string(target_doc.text[:target_doc.used_text])
				full_range = common.get_token_range(decl^, decl_src)
			}
		}
	}

	call_hierarchy_ensure_range_contains(&full_range, sel_range)

	detail: Maybe(string) = nil
	if symbol.signature != "" {
		detail = strings.clone(symbol.signature, allocator)
	}

	return CallHierarchyItem {
		name           = strings.clone(symbol.name, allocator),
		kind           = .Function,
		detail         = detail,
		uri            = strings.clone(symbol.uri, allocator),
		range          = full_range,
		selectionRange = sel_range,
	}
}

@(private = "file")
call_hierarchy_find_proc_decl :: proc(
	document: ^Document,
	selection_range: common.Range,
	name: string,
) -> (
	decl: ^ast.Value_Decl,
	proc_lit: ^ast.Proc_Lit,
	name_node: ^ast.Expr,
	found: bool,
) {
	src := string(document.text[:document.used_text])

	ProcSearchData :: struct {
		src:       string,
		sel_range: common.Range,
		name:      string,
		decl:      ^ast.Value_Decl,
		proc_lit:  ^ast.Proc_Lit,
		name_node: ^ast.Expr,
		found:     bool,
		exact:     bool,
	}

	data := ProcSearchData {
		src       = src,
		sel_range = selection_range,
		name      = name,
	}

	visitor := ast.Visitor {
		data  = &data,
		visit = proc(v: ^ast.Visitor, node: ^ast.Node) -> ^ast.Visitor {
			if node == nil {
				return nil
			}
			d := cast(^ProcSearchData)v.data
			if d.exact {
				return nil
			}

			if vd, ok := node.derived.(^ast.Value_Decl); ok {
				for n, i in vd.names {
					if n == nil {
						continue
					}
					nr := common.get_token_range(n^, d.src)
					matches_exact := nr == d.sel_range
					matches_start := nr.start == d.sel_range.start
					matches_name_line := false
					if !matches_start && d.name != "" {
						if ident, is_ident := n.derived.(^ast.Ident); is_ident {
							matches_name_line = ident.name == d.name && nr.start.line == d.sel_range.start.line
						}
					}

					if matches_exact || matches_start || matches_name_line {
						var_proc: ^ast.Proc_Lit = nil
						if i < len(vd.values) && vd.values[i] != nil {
							if pl, is_pl := vd.values[i].derived.(^ast.Proc_Lit); is_pl {
								var_proc = pl
							}
						}
						if !d.found || matches_exact || (matches_start && !d.exact) {
							d.decl = vd
							d.proc_lit = var_proc
							d.name_node = n
							d.found = true
							d.exact = matches_exact
						}
					}
				}
			}

			return v
		},
	}

	for top in document.ast.decls {
		if top != nil {
			ast.walk(&visitor, top)
			if data.exact {
				break
			}
		}
	}

	return data.decl, data.proc_lit, data.name_node, data.found
}

@(private = "file")
call_hierarchy_find_enclosing_proc :: proc(
	document: ^Document,
	offset: int,
) -> (
	decl: ^ast.Value_Decl,
	proc_lit: ^ast.Proc_Lit,
	name_node: ^ast.Expr,
	found: bool,
) {
	EnclosingSearchData :: struct {
		offset:    int,
		decl:      ^ast.Value_Decl,
		proc_lit:  ^ast.Proc_Lit,
		name_node: ^ast.Expr,
		found:     bool,
	}

	data := EnclosingSearchData {
		offset = offset,
	}

	visitor := ast.Visitor {
		data  = &data,
		visit = proc(v: ^ast.Visitor, node: ^ast.Node) -> ^ast.Visitor {
			if node == nil {
				return nil
			}
			d := cast(^EnclosingSearchData)v.data
			if vd, ok := node.derived.(^ast.Value_Decl); ok {
				for val, i in vd.values {
					if val == nil || i >= len(vd.names) {
						continue
					}
					if pl, is_pl := val.derived.(^ast.Proc_Lit); is_pl && pl.body != nil {
						if position_in_node(pl.body, d.offset) {
							d.decl = vd
							d.proc_lit = pl
							d.name_node = vd.names[i]
							d.found = true
							return v
						}
					}
				}
				// Prune top-level decls that don't contain the offset.
				if !position_in_node(vd, d.offset) {
					return nil
				}
			}
			return v
		},
	}

	for top in document.ast.decls {
		if top != nil && position_in_node(top, offset) {
			ast.walk(&visitor, top)
		}
	}

	return data.decl, data.proc_lit, data.name_node, data.found
}

@(private = "file")
call_hierarchy_ensure_range_contains :: proc(outer: ^common.Range, inner: common.Range) {
	if inner.start.line < outer.start.line ||
	   (inner.start.line == outer.start.line && inner.start.character < outer.start.character) {
		outer.start = inner.start
	}
	if outer.end.line < inner.end.line ||
	   (outer.end.line == inner.end.line && outer.end.character < inner.end.character) {
		outer.end = inner.end
	}
}

@(private = "file")
call_hierarchy_group_key :: proc(uri: string, sel_range: common.Range) -> string {
	return fmt.tprintf(
		"%s|%d|%d",
		strings.to_lower(uri, context.temp_allocator),
		sel_range.start.line,
		sel_range.start.character,
	)
}

@(private = "file")
call_hierarchy_append_unique_range :: proc(ranges: ^[dynamic]common.Range, r: common.Range) {
	for existing in ranges^ {
		if existing == r {
			return
		}
	}
	append(ranges, r)
}

@(private = "file")
call_hierarchy_range_less :: proc(a, b: common.Range) -> bool {
	if a.start.line != b.start.line {
		return a.start.line < b.start.line
	}
	if a.start.character != b.start.character {
		return a.start.character < b.start.character
	}
	if a.end.line != b.end.line {
		return a.end.line < b.end.line
	}
	return a.end.character < b.end.character
}

@(private = "file")
call_hierarchy_sort_ranges :: proc(ranges: []common.Range) {
	slice.sort_by(ranges, call_hierarchy_range_less)
}

@(private = "file")
call_hierarchy_item_less :: proc(a, b: CallHierarchyItem) -> bool {
	if a.uri != b.uri {
		return a.uri < b.uri
	}
	if a.selectionRange != b.selectionRange {
		return call_hierarchy_range_less(a.selectionRange, b.selectionRange)
	}
	return a.name < b.name
}
