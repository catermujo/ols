package server

import "base:runtime"

import "core:fmt"
import "core:log"
import "core:mem"
import "core:odin/ast"
import "core:odin/parser"
import "core:odin/tokenizer"
import "core:os"
import "core:path/filepath"
import path "core:path/slashpath"
import "core:slice"
import "core:strings"

import "src:common"
import "src:spall"

reference_dir_blacklist :: []string{"node_modules", ".git"}

reference_path_is_excluded :: proc(fullpath: string) -> bool {
	forward_path, _ := filepath.replace_separators(fullpath, '/', context.temp_allocator)
	lower_path := strings.to_lower(forward_path, context.temp_allocator)

	for exclude_path in common.config.profile.exclude_path {
		exclude_forward, _ := filepath.replace_separators(exclude_path, '/', context.temp_allocator)
		lower_exclude := strings.to_lower(exclude_forward, context.temp_allocator)

		if strings.has_suffix(lower_exclude, "/**") {
			prefix := lower_exclude[:len(lower_exclude) - 3]
			if lower_path == prefix ||
			   (strings.has_prefix(lower_path, prefix) &&
			    len(lower_path) > len(prefix) &&
			    lower_path[len(prefix)] == '/') {
				return true
			}
		} else if lower_path == lower_exclude {
			return true
		}
	}

	return false
}

reference_normalize_path :: proc(fullpath: string) -> string {
	normalized_path, err := filepath.clean(fullpath, context.temp_allocator)
	if err != nil do normalized_path = fullpath
	forward_path, _ := filepath.replace_separators(normalized_path, '/', context.temp_allocator)
	return forward_path
}

reference_should_skip_dir :: proc(fullpath: string) -> bool {
	forward_path := reference_normalize_path(fullpath)
	dir_name := filepath.base(forward_path)

	for blacklist in reference_dir_blacklist {
		if blacklist == dir_name {
			return true
		}
	}

	return reference_path_is_excluded(forward_path)
}

add_reference_candidate_path :: proc(paths: ^map[string]struct{}, fullpath: string) {
	normalized_path := reference_normalize_path(fullpath)
	if _, exists := paths[normalized_path]; exists {
		return
	}

	paths[strings.clone(normalized_path, context.temp_allocator)] = {}
}

collect_reference_package_files :: proc(pkg_name: string, paths: ^map[string]struct{}) {
	matches, err := filepath.glob(fmt.tprintf("%s/*.odin", pkg_name), context.temp_allocator)
	if err != nil && err != .Not_Exist {
		return
	}

	for fullpath in matches {
		add_reference_candidate_path(paths, fullpath)
	}
}

reference_open_document_source :: proc(fullpath: string) -> (string, string, bool) {
	normalized_path := reference_normalize_path(fullpath)
	for _, &document in document_storage.documents {
		if document.client_owned &&
		   strings.equal_fold(reference_normalize_path(document.fullpath), normalized_path) {
			return string(document.text[:document.used_text]), document.fullpath, true
		}
	}
	return "", "", false
}

reference_open_document_path_is_skipped :: proc(fullpath: string) -> bool {
	normalized_path := reference_normalize_path(fullpath)
	if reference_path_is_excluded(normalized_path) do return true

	dir := filepath.dir(normalized_path)
	for {
		if reference_should_skip_dir(dir) do return true
		parent := filepath.dir(dir)
		if parent == dir || dir == "" do break
		dir = parent
	}
	return false
}

reference_workspace_path_is_in_scope :: proc(fullpath: string) -> bool {
	if reference_open_document_path_is_skipped(fullpath) do return false

	normalized_path := reference_normalize_path(fullpath)
	for workspace in common.config.workspace_folders {
		uri, valid := common.parse_uri(workspace.uri, context.temp_allocator)
		if !valid do continue
		root := reference_normalize_path(uri.path)
		if strings.equal_fold(normalized_path, root) ||
		   (strings.has_prefix(normalized_path, root) &&
		    len(normalized_path) > len(root) && normalized_path[len(root)] == '/') {
			return true
		}
	}
	return false
}

reference_resolve_import_path :: proc(file_dir, import_path: string) -> (string, bool) {
	if len(import_path) < 2 || import_path[0] != '"' || import_path[len(import_path) - 1] != '"' {
		return "", false
	}

	inner := import_path[1:len(import_path) - 1]
	if i := strings.index_byte(inner, ':'); i > 0 && i < len(inner) - 1 {
		collection := inner[:i]
		subpath := inner[i + 1:]
		dir, ok := common.config.collections[collection]
		if !ok {
			return "", false
		}

		full := path.join(elems = {dir, subpath}, allocator = context.temp_allocator)
		return reference_normalize_path(full), true
	}

	full := path.join(elems = {file_dir, inner}, allocator = context.temp_allocator)
	return reference_normalize_path(full), true
}

reference_source_imports_package :: proc(file_dir, logical_path, src, target_pkg: string) -> bool {
	if common.has_ignore_file_tag(src) do return false

	tok: tokenizer.Tokenizer
	tokenizer.init(&tok, src, logical_path, nil)
	previous_kind: tokenizer.Token_Kind
	for {
		token := tokenizer.scan(&tok)
		if token.kind == .EOF do break
		is_foreign_import := token.kind == .Import && previous_kind == .Foreign
		previous_kind = token.kind
		if is_foreign_import || token.kind != .Import do continue

		path_token := tokenizer.scan(&tok)
		if path_token.kind == .Ident {
			path_token = tokenizer.scan(&tok)
		}
		if path_token.kind != .String do continue

		imported_pkg, import_ok := reference_resolve_import_path(file_dir, path_token.text)
		if import_ok && strings.equal_fold(imported_pkg, target_pkg) {
			return true
		}
	}

	return false
}

ReferenceOpenSource :: struct {
	normalized_path: string,
	source:          string,
}

collect_workspace_reference_candidates :: proc(pkg_name: string, paths: ^map[string]struct{}) {
	builtin_pkg := is_builtin_pkg(pkg_name)
	normalized_pkg := builtin_pkg ? "" : reference_normalize_path(pkg_name)

	if workspace_index_is_ready() && !builtin_pkg {
		workspace_index_collect_reference_candidates(normalized_pkg, paths)
		for _, &document in document_storage.documents {
			if !document.client_owned || !strings.has_suffix(document.fullpath, ".odin") do continue
			if !reference_workspace_path_is_in_scope(document.fullpath) do continue
			doc_norm := reference_normalize_path(document.fullpath)
			file_dir := reference_normalize_path(filepath.dir(doc_norm))
			source := string(document.text[:document.used_text])
			if strings.equal_fold(file_dir, normalized_pkg) ||
			   reference_source_imports_package(file_dir, doc_norm, source, normalized_pkg) {
				add_reference_candidate_path(paths, doc_norm)
			} else {
				delete_key(paths, doc_norm)
			}
		}
		return
	}

	open_sources := make(map[string]ReferenceOpenSource, 16, context.temp_allocator)
	for _, &document in document_storage.documents {
		if !document.client_owned || !strings.has_suffix(document.fullpath, ".odin") do continue
		if !reference_workspace_path_is_in_scope(document.fullpath) do continue
		normalized_path := reference_normalize_path(document.fullpath)
		key := strings.to_lower(normalized_path, context.temp_allocator)
		open_sources[key] = {
			normalized_path = normalized_path,
			source          = string(document.text[:document.used_text]),
		}
	}

	scan_arena: runtime.Arena
	if !builtin_pkg {
		_ = runtime.arena_init(&scan_arena, mem.Megabyte * 2, runtime.default_allocator())
	}
	defer if !builtin_pkg {
		runtime.arena_destroy(&scan_arena)
	}

	for workspace in common.config.workspace_folders {
		uri, valid := common.parse_uri(workspace.uri, context.temp_allocator)
		if !valid do continue
		physical_root, _ := os.get_absolute_path(uri.path, context.temp_allocator)
		w := os.walker_create(uri.path)
		defer os.walker_destroy(&w)
		for info in os.walker_walk(&w) {
			logical_path := info.fullpath
			if physical_root != "" && strings.has_prefix(info.fullpath, physical_root) &&
			   len(info.fullpath) > len(physical_root) && info.fullpath[len(physical_root)] == '/' {
				logical_path = fmt.tprintf("%s%s", uri.path, info.fullpath[len(physical_root):])
			}
			if info.type == .Directory {
				if reference_should_skip_dir(logical_path) do os.walker_skip_dir(&w)
				continue
			}
			if info.fullpath == "" || !strings.has_suffix(info.name, ".odin") do continue

			normalized_path := reference_normalize_path(logical_path)
			if builtin_pkg {
				add_reference_candidate_path(paths, normalized_path)
				continue
			}

			key := strings.to_lower(normalized_path, context.temp_allocator)
			if key in open_sources do continue

			file_dir := reference_normalize_path(filepath.dir(normalized_path))
			if strings.equal_fold(file_dir, normalized_pkg) {
				add_reference_candidate_path(paths, normalized_path)
				continue
			}

			runtime.arena_free_all(&scan_arena)
			data, err := os.read_entire_file(info.fullpath, runtime.arena_allocator(&scan_arena))
			if err != nil {
				log.warnf("failed to read file for references %v: %v", info.fullpath, err)
				continue
			}
			if reference_source_imports_package(file_dir, normalized_path, string(data), normalized_pkg) {
				add_reference_candidate_path(paths, normalized_path)
			}
		}
	}

	for _, open_doc in open_sources {
		if builtin_pkg {
			add_reference_candidate_path(paths, open_doc.normalized_path)
			continue
		}
		file_dir := reference_normalize_path(filepath.dir(open_doc.normalized_path))
		if strings.equal_fold(file_dir, normalized_pkg) ||
		   reference_source_imports_package(file_dir, open_doc.normalized_path, open_doc.source, normalized_pkg) {
			add_reference_candidate_path(paths, open_doc.normalized_path)
		}
	}
}

prepare_references :: proc(
	document: ^Document,
	ast_context: ^AstContext,
	position_context: ^DocumentPositionContext,
) -> (
	symbol: Symbol,
	resolve_flag: ResolveReferenceFlag,
	ok: bool,
) {
	spall.trace(#procedure, document.fullpath)

	pkg := ""

	if position_context.label != nil && position_in_node(position_context.label, position_context.position) {
		if symbol, ok := resolve_label(ast_context, position_context.label.name); ok {
			return symbol, .Identifier, true
		}
	}

	if position_context.enum_type != nil {
		found := false
		done_enum: for field in position_context.enum_type.fields {
			if ident, ok := field.derived.(^ast.Ident); ok {
				if position_in_node(ident, position_context.position) {
					symbol = Symbol {
						pkg   = ast_context.current_package,
						range = common.get_token_range(ident, ast_context.file.src),
					}
					found = true
					resolve_flag = .Field
					break done_enum
				}
			} else if value, ok := field.derived.(^ast.Field_Value); ok {
				if position_in_node(value.field, position_context.position) {
					symbol = Symbol {
						range = common.get_token_range(value.field, ast_context.file.src),
						pkg   = ast_context.current_package,
					}
					found = true
					resolve_flag = .Field
					break done_enum
				} else if position_in_node(value.value, position_context.position) {
					if ident, ok := value.value.derived.(^ast.Ident); ok {
						symbol, ok = resolve_location_identifier(ast_context, ident^)
						if !ok {
							return
						}

						found = true
						resolve_flag = .Identifier
						break done_enum
					}
				}
			}
		}
		if !found {
			return
		}
	} else if position_context.bitset_type != nil {
		if position_in_node(position_context.bitset_type.elem, position_context.position) {
			symbol, ok = resolve_location_type_expression(ast_context, position_context.bitset_type.elem)
			if !ok {
				return
			}
			resolve_flag = .Identifier
		}
		return
	} else if position_context.union_type != nil {
		found := false
		for variant in position_context.union_type.variants {
			if position_in_node(variant, position_context.position) {
				if ident, _, ok := unwrap_pointer_ident(variant); ok {
					symbol, ok = resolve_location_identifier(ast_context, ident)
					resolve_flag = .Identifier

					if !ok {
						return
					}

					found = true

					break
				} else {
					return
				}
			}
		}
		if !found {
			return
		}

	} else if position_context.field_value != nil &&
	   !is_expr_basic_lit(position_context.field_value.field) &&
	   position_in_node(position_context.field_value.field, position_context.position) {
		if field_value_is_named_call_arg(position_context) {
			symbol, ok = resolve_location_proc_param_name(ast_context, position_context)
			if !ok {
				return
			}
		} else if position_context.comp_lit != nil {
			symbol, ok = resolve_location_comp_lit_field(ast_context, position_context)
			if !ok {
				return
			}
		} else if position_context.call != nil {
			symbol, ok = resolve_location_proc_param_name(ast_context, position_context)
			if !ok {
				return
			}
		}

		resolve_flag = .Field
	} else if position_context.selector_expr != nil {
		if position_in_node(position_context.selector, position_context.position) &&
		   position_context.identifier != nil {
			ident := position_context.identifier.derived.(^ast.Ident)

			symbol, ok = resolve_location_identifier(ast_context, ident^)

			if !ok {
				return
			}

			resolve_flag = .Identifier
		} else {
			symbol, ok = resolve_location_selector(ast_context, position_context.selector_expr)
			symbol.flags -= {.Local}

			resolve_flag = .Field
		}
	} else if position_context.implicit {
		resolve_flag = .Field

		symbol, ok = resolve_location_implicit_selector(
			ast_context,
			position_context,
			position_context.implicit_selector_expr,
		)
		symbol.flags -= {.Local}

		if !ok {
			return
		}
	} else {
		// The order of these is important as a lot of the above can be defined within a struct so we
		// need to make sure we resolve that last
		if position_context.bit_field_type != nil {
			for field in position_context.bit_field_type.fields {
				if position_in_node(field.name, position_context.position) {
					symbol = Symbol {
						range = common.get_token_range(field.name, ast_context.file.src),
						pkg   = ast_context.current_package,
						uri   = document.uri.uri,
					}
					return symbol, .Field, true
				}
				if position_in_node(field.type, position_context.position) {
					node := get_desired_expr(field.type, position_context.position)
					if symbol, ok = resolve_location_type_expression(ast_context, node); ok {
						return symbol, .Identifier, true
					}
				}
			}
		}

		if position_context.struct_type != nil {
			for field in position_context.struct_type.fields.list {
				for name in field.names {
					if position_in_node(name, position_context.position) {
						symbol = Symbol {
							range = common.get_token_range(name, ast_context.file.src),
							pkg   = ast_context.current_package,
							uri   = document.uri.uri,
						}
						return symbol, .Field, true
					}
				}
				if position_in_node(field.type, position_context.position) {
					node := get_desired_expr(field.type, position_context.position)
					if symbol, ok = resolve_location_type_expression(ast_context, node); ok {
						return symbol, .Identifier, true
					}
				}
			}
		}

		if position_context.identifier != nil {
			ident := position_context.identifier.derived.(^ast.Ident)
			symbol, ok = resolve_location_identifier(ast_context, ident^)

			resolve_flag = .Identifier

			if !ok {
				return
			}
		} else {
			return
		}
	}
	if symbol.uri == "" {
		symbol.uri = document.uri.uri
	}

	return symbol, resolve_flag, true
}

get_target_name :: proc(position_context: ^DocumentPositionContext, resolve_flag: ResolveReferenceFlag) -> string {
	if resolve_flag == .Field {
		if position_context.field != nil {
			if ident, ok := position_context.field.derived.(^ast.Ident); ok {
				return ident.name
			}
		}

		if position_context.implicit_selector_expr != nil {
			return position_context.implicit_selector_expr.field.name
		}
	}

	if position_context.identifier != nil {
		if ident, ok := position_context.identifier.derived.(^ast.Ident); ok {
			return ident.name
		}
	}

	return ""
}

reference_symbols_match :: proc(a, b: Symbol) -> bool {
	return strings.equal_fold(a.uri, b.uri) && a.range == b.range
}

reference_location_in_list :: proc(uri: string, range: common.Range, locations: []common.Location) -> bool {
	for location in locations {
		if strings.equal_fold(uri, location.uri) && range == location.range {
			return true
		}
	}
	return false
}

collect_alias_definition_locations :: proc(
	document: ^Document,
	search_symbol: Symbol,
	config: ^common.Config,
	allocator := context.allocator,
) -> []common.Location {
	locations := make([dynamic]common.Location, 0, allocator)
	if config == nil || !config.enable_definition_skip_aliases {
		return locations[:]
	}

	alias_context := make_ast_context(
		document.ast,
		document.imports,
		document.package_name,
		document.uri.uri,
		document.fullpath,
		allocator,
	)
	get_globals(document.ast, &alias_context)
	alias_context.current_package = alias_context.document_package

	for _, global in alias_context.globals {
		if global.name_expr == nil || global.expr == nil {
			continue
		}
		#partial switch _ in global.expr.derived {
		case ^ast.Ident, ^ast.Selector_Expr:
		case:
			continue
		}

		alias_ident, alias_ident_ok := global.name_expr.derived.(^ast.Ident)
		if !alias_ident_ok do continue
		alias_symbol, alias_symbol_ok := resolve_location_identifier(&alias_context, alias_ident^)
		if !alias_symbol_ok do continue
		resolved := skip_definition_aliases(&alias_context, alias_symbol, alias_ident.name)
		if reference_symbols_match(resolved, alias_symbol) || !reference_symbols_match(resolved, search_symbol) {
			continue
		}

		append(&locations, common.Location {
			uri   = strings.clone(document.uri.uri, allocator),
			range = common.get_token_range(global.name_expr, document.ast.src),
		})
	}
	return locations[:]
}

reference_node_name :: proc(node: ^ast.Node, symbol: Symbol) -> string {
	if node != nil {
		#partial switch n in node.derived {
		case ^ast.Ident:
			return n.name
		case ^ast.Implicit_Selector_Expr:
			return n.field.name
		}
	}
	return symbol.name
}

reference_resolve_alias :: proc(
	ast_context: ^AstContext,
	symbol: Symbol,
	name: string,
	config: ^common.Config,
) -> Symbol {
	if config == nil || !config.enable_definition_skip_aliases || name == "" {
		return symbol
	}
	return skip_definition_aliases(ast_context, symbol, name)
}

symbol_has_known_aliases :: proc(ast_context: ^AstContext, search_symbol: Symbol) -> bool {
	if search_symbol.name == "" {
		return false
	}

	for _, global in ast_context.globals {
		if global.name_expr == nil || global.value_expr == nil do continue
		#partial switch e in global.value_expr.derived {
		case ^ast.Ident:
			if e.name == search_symbol.name &&
			   strings.equal_fold(ast_context.document_package, search_symbol.pkg) {
				return true
			}
		case ^ast.Selector_Expr:
			if e.field == nil do continue
			if field, ok := e.field.derived.(^ast.Ident); ok && field.name == search_symbol.name {
				return true
			}
		}
	}

	for pkg_name, pkg in indexer.index.collection.packages {
		for _, sym in pkg.symbols {
			if .Distinct in sym.flags do continue
			expr := sym.value_expr
			if expr == nil {
				if value, ok := sym.value.(SymbolGenericValue); ok do expr = value.expr
			}
			if expr == nil do continue
			#partial switch e in expr.derived {
			case ^ast.Ident:
				if e.name == search_symbol.name && strings.equal_fold(pkg_name, search_symbol.pkg) {
					return true
				}
			case ^ast.Selector_Expr:
				if e.field == nil do continue
				if field, ok := e.field.derived.(^ast.Ident); ok && field.name == search_symbol.name {
					return true
				}
			}
		}
	}

	return false
}

resolve_references :: proc(
	document: ^Document,
	ast_context: ^AstContext,
	position_context: ^DocumentPositionContext,
	config: ^common.Config,
	current_file_only := false,
	include_declaration := true,
) -> (
	[]common.Location,
	bool,
) {
	spall.trace(#procedure, document.fullpath)

	locations := make([dynamic]common.Location, 0, ast_context.allocator)
	fullpaths := make([dynamic]string, 0, context.temp_allocator)

	symbol, resolve_flag, ok := prepare_references(document, ast_context, position_context)
	if !ok {
		return {}, true
	}
	target_name := get_target_name(position_context, resolve_flag)
	search_symbol := reference_resolve_alias(ast_context, symbol, target_name, config)
	alias_definition_locations := collect_alias_definition_locations(
		document,
		search_symbol,
		config,
		ast_context.allocator,
	)

	if config != nil &&
	   config.enable_definition_skip_aliases &&
	   .Local not_in search_symbol.flags &&
	   search_symbol.type != .Field &&
	   search_symbol.type != .EnumMember &&
	   symbol_has_known_aliases(ast_context, search_symbol) {
		target_name = ""
	}

	symbols_and_nodes := resolve_entire_file_for_references(document, ast_context.allocator, resolve_flag, target_name)

	for k, v in symbols_and_nodes {
		resolved_symbol := reference_resolve_alias(
			ast_context,
			v.symbol,
			reference_node_name(v.node, v.symbol),
			config,
		)
		if reference_symbols_match(resolved_symbol, search_symbol) {
			node_uri := common.create_uri(tokenizer.file_path(v.node.pos.file), ast_context.allocator)
			range := common.get_token_range(v.node^, ast_context.file.src)
			if reference_location_in_list(node_uri.uri, range, alias_definition_locations) {
				continue
			}

			if !include_declaration && resolved_symbol.range == range &&
			   strings.equal_fold(node_uri.uri, resolved_symbol.uri) {
				// This is the declaration and so we skip it
				continue
			}

			//We don't have to have the `.` with, otherwise it renames the dot.
			if _, ok := v.node.derived.(^ast.Implicit_Selector_Expr); ok {
				range.start.character += 1
			}

			location := common.Location {
				range = range,
				uri   = strings.clone(node_uri.uri, ast_context.allocator),
			}

			append(&locations, location)
		}
	}

	if .Local in search_symbol.flags || current_file_only {
		return locations[:], true
	}

	candidate_paths := make(map[string]struct{}, 0, context.temp_allocator)
	if !is_builtin_pkg(search_symbol.pkg) {
		collect_reference_package_files(search_symbol.pkg, &candidate_paths)
	}

	when !ODIN_TEST {
		collect_workspace_reference_candidates(search_symbol.pkg, &candidate_paths)
	}

	live_candidate_paths := make(map[string]string, 0, context.temp_allocator)
	for fullpath in candidate_paths {
		_, document_path, open := reference_open_document_source(fullpath)
		if !open do continue
		normalized_path := reference_normalize_path(fullpath)
		live_candidate_paths[strings.clone(normalized_path, context.temp_allocator)] = strings.clone(document_path, context.temp_allocator)
	}

	seen_candidate_paths := make(map[string]struct{}, 0, context.temp_allocator)
	document_path := reference_normalize_path(document.fullpath)
	for fullpath in candidate_paths {
		normalized_path := reference_normalize_path(fullpath)
		if strings.equal_fold(normalized_path, document_path) || normalized_path in seen_candidate_paths do continue
		seen_candidate_paths[strings.clone(normalized_path, context.temp_allocator)] = {}

		candidate_path := fullpath
		if live_path, open := live_candidate_paths[normalized_path]; open {
			candidate_path = live_path
		}
		append(&fullpaths, strings.clone(candidate_path, context.temp_allocator))
	}

	reset_ast_context(ast_context)


	arena: runtime.Arena
	_ = runtime.arena_init(&arena, mem.Megabyte * 40, context.temp_allocator)
	defer runtime.arena_destroy(&arena)
	previous_allocator := context.allocator
	defer context.allocator = previous_allocator

	for fullpath in slice.unique(fullpaths[:]) {
		if request_is_cancelled() do return {}, false
		runtime.arena_free_all(&arena)
		context.allocator = runtime.arena_allocator(&arena)

		fullpath := fullpath
		when ODIN_OS == .Windows {
			path := common.get_case_sensitive_path(fullpath, context.temp_allocator)
			fullpath, _ = filepath.replace_separators(path, '/', context.allocator)
		}
		dir := filepath.dir(fullpath)
		base := filepath.base(dir)

		data: []u8
		if source, _, open := reference_open_document_source(fullpath); open {
			data = transmute([]u8)source
		} else {
			disk_data, err := os.read_entire_file(fullpath, context.allocator)
			if err != nil {
				log.errorf("failed to read entire file for indexing %v: %v", fullpath, err)
				continue
			}
			data = disk_data
		}
		if common.has_ignore_file_tag(string(data)) || file_when_tags_exclude(string(data), fullpath) {
			continue
		}

		if target_name != "" && !strings.contains(string(data), target_name) {
			continue
		}

		p := parser.Parser {
			flags = {.Optional_Semicolons},
		}
		if !is_ols_builtin_file(fullpath) {
			p.err = log_error_handler
			p.warn = log_warning_handler
		}

		pkg := new(ast.Package)
		pkg.kind = .Normal
		pkg.fullpath = fullpath
		pkg.name = base

		if base == "runtime" {
			pkg.kind = .Runtime
		}

		file := ast.File {
			fullpath = fullpath,
			src      = string(data),
			pkg      = pkg,
		}

		ok := parse_file(&p, &file)

		if !ok || (!is_ols_builtin_file(fullpath) &&
		   (file.syntax_error_count > 0 || file.pkg_decl == nil)) {
			if !is_ols_builtin_file(fullpath) {
				log.warnf("skipping reference search in %v after parse failure", fullpath)
			}
			continue
		}

		uri := common.create_uri(fullpath, context.allocator)

		document := Document {
			ast = file,
		}

		document.uri = uri
		document.text = transmute([]u8)file.src
		document.used_text = len(file.src)

		document_setup(&document)

		parse_imports(&document, &common.config)

		in_pkg := false
		for pkg in document.imports {
			if strings.equal_fold(pkg.name, search_symbol.pkg) {
				in_pkg = true
				break
			}
		}

		if in_pkg || strings.equal_fold(search_symbol.pkg, document.package_name) {
			alias_definition_locations := collect_alias_definition_locations(
				&document,
				search_symbol,
				config,
				context.allocator,
			)
			candidate_ast_context := make_ast_context(
				document.ast,
				document.imports,
				document.package_name,
				document.uri.uri,
				document.fullpath,
				ast_context.allocator,
			)
			if config != nil && config.enable_definition_skip_aliases {
				get_globals(document.ast, &candidate_ast_context)
			}

			symbols_and_nodes := resolve_entire_file_for_references(&document, context.allocator, resolve_flag, target_name)
			for k, v in symbols_and_nodes {
				resolved_symbol := reference_resolve_alias(
					&candidate_ast_context,
					v.symbol,
					reference_node_name(v.node, v.symbol),
					config,
				)
				if reference_symbols_match(resolved_symbol, search_symbol) {
					node_uri := common.create_uri(tokenizer.file_path(v.node.pos.file), ast_context.allocator)
					range := common.get_token_range(v.node^, string(document.text))
					if reference_location_in_list(node_uri.uri, range, alias_definition_locations) {
						continue
					}

					if !include_declaration &&
					   resolved_symbol.range == range &&
					   strings.equal_fold(node_uri.uri, resolved_symbol.uri) {
						// This is the declaration and so we skip it
						continue
					}
					//We don't have to have the `.` with, otherwise it renames the dot.
					if _, ok := v.node.derived.(^ast.Implicit_Selector_Expr); ok {
						range.start.character += 1
					}
					location := common.Location {
						range = range,
						uri   = strings.clone(node_uri.uri, ast_context.allocator),
					}
					append(&locations, location)
				}
			}
		}
	}

	return locations[:], true
}

get_references :: proc(
	document: ^Document,
	position: common.Position,
	current_file_only := false,
	include_declaration := true,
	config: ^common.Config,
) -> (
	[]common.Location,
	bool,
) {
	if common.config.enable_compiler_semantics {
		if locations, ok := semantics_references(document, position, current_file_only, include_declaration); ok {
			return locations, true
		}
	}

	ast_context := make_ast_context(
		document.ast,
		document.imports,
		document.package_name,
		document.uri.uri,
		document.fullpath,
		context.temp_allocator,
	)

	position_context, ok := get_document_position_context(document, position, .Hover)
	if !ok {
		log.warn("Failed to get position context")
		return {}, false
	}

	ast_context.position_hint = position_context.hint
	ast_context.current_package = ast_context.document_package

	get_globals(document.ast, &ast_context)
	get_locals(&ast_context, &position_context)

	locations, ok2 := resolve_references(
		document,
		&ast_context,
		&position_context,
		config,
		current_file_only,
		include_declaration = include_declaration,
	)

	temp_locations := make([dynamic]common.Location, 0, context.temp_allocator)

	for location in locations {
		temp_location := common.Location {
			range = location.range,
			uri   = strings.clone(location.uri, context.temp_allocator),
		}
		append(&temp_locations, temp_location)
	}

	return temp_locations[:], ok2
}
