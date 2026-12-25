package server

import "base:intrinsics"
import "base:runtime"

import "core:fmt"
import "core:hash"
import "core:mem/virtual"
import "core:odin/ast"
import "core:odin/parser"
import "core:odin/tokenizer"
import "core:os"
import "core:path/filepath"
import path "core:path/slashpath"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

import "src:common"

WORKSPACE_INDEX_CACHE_MAGIC    :: "OLSI"
WORKSPACE_INDEX_CACHE_VERSION  :: u32(2)
WORKSPACE_INDEX_PROGRESS_TOKEN :: "OLS_WORKSPACE_INDEX"

workspace_index_dir_blacklist :: []string{
	".git",
	".jj",
	".hg",
	".svn",
	"node_modules",
	".venv",
	"__pycache__",
	"build",
	"dist",
	"out",
}

Workspace_Index_Symbol :: struct {
	name:            string,
	kind:            SymbolKind,
	range:           common.Range,
	private_file:    bool,
	private_package: bool,
}

Workspace_Index_File :: struct {
	mtime_ns: i64,
	size:     i64,
	pkg_dir:  string,
	ignored:  bool,
	imports:  [dynamic]string,
	symbols:  [dynamic]Workspace_Index_Symbol,
}

Workspace_Index_Snapshot :: struct {
	roots:        [dynamic]string,
	collections:  map[string]string,
	exclude_path: [dynamic]string,
	skip_hidden:  bool,
	progress:     bool,
	defines:      map[string]string,
	profile_os:   string,
	profile_arch: string,
	writer:       ^Writer,
	cache_path:   string,
}

Workspace_Index :: struct {
	mutex:               sync.RW_Mutex,
	files:               map[string]Workspace_Index_File,
	importers_by_pkg:    map[string]map[string]struct{},
	files_by_pkg:        map[string]map[string]struct{},
	bg_thread:           ^thread.Thread,
	stop_requested:      bool,
	ready:               bool,
	cache_path_override: string,
}

workspace_index: Workspace_Index

@(private = "file")
Cached_External_Collection :: struct {
	root_path:     string,
	root_mtime_ns: i64,
	aliases:       [dynamic]string,
}

@(private = "file")
Parse_Job_Context :: struct {
	discovered:     []Discovered_Odin_File,
	to_parse:       []int,
	results:        []Workspace_Index_File,
	ok_flags:       []bool,
	next_idx:       int,
	completed:      int,
	active_workers: int,
	collections:    map[string]string,
	defines:        map[string]string,
	profile_os:     string,
	profile_arch:   string,
}

@(private = "file")
Discovered_Odin_File :: struct {
	fullpath:  string,
	norm_path: string,
	mtime_ns:  i64,
	size:      i64,
}

workspace_index_normalize_path :: proc(fullpath: string, allocator := context.temp_allocator) -> string {
	cleaned, err := filepath.clean(fullpath, allocator)
	if err != nil {
		cleaned = fullpath
	}
	forward, _ := filepath.replace_separators(cleaned, '/', allocator)
	return forward
}

@(private = "file")
workspace_index_is_hidden_dir_name :: proc(dir_name: string) -> bool {
	return len(dir_name) > 0 && dir_name[0] == '.' && dir_name != "." && dir_name != ".."
}

@(private = "file")
workspace_index_dir_name_blacklisted :: proc(dir_name: string) -> bool {
	for blocked in workspace_index_dir_blacklist {
		if blocked == dir_name {
			return true
		}
	}
	return false
}

@(private = "file")
path_is_within_root :: proc(candidate_norm, root_norm: string) -> bool {
	cand := strings.trim_right(candidate_norm, "/")
	root := strings.trim_right(root_norm, "/")
	if root == "" {
		return false
	}
	if cand == root {
		return true
	}
	return len(cand) > len(root) && strings.has_prefix(cand, root) && cand[len(root)] == '/'
}

@(private = "file")
workspace_index_path_is_excluded :: proc(forward_path: string, exclude_paths: []string) -> bool {
	if len(exclude_paths) == 0 {
		return false
	}
	lower_path := strings.to_lower(forward_path, context.temp_allocator)
	for exclude_path in exclude_paths {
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
		} else if strings.has_suffix(lower_exclude, "**") {
			prefix := strings.trim_right(lower_exclude[:len(lower_exclude) - 2], "/")
			if prefix != "" && strings.contains(lower_path, prefix) {
				return true
			}
		} else if lower_path == lower_exclude {
			return true
		}
	}
	return false
}

@(private = "file")
workspace_index_should_skip_dir :: proc(forward_path: string, exclude_paths: []string) -> bool {
	dir_name := filepath.base(forward_path)
	if workspace_index_is_hidden_dir_name(dir_name) || workspace_index_dir_name_blacklisted(dir_name) {
		return true
	}
	return workspace_index_path_is_excluded(forward_path, exclude_paths)
}

@(private = "file")
workspace_index_should_skip_file :: proc(forward_path: string, exclude_paths: []string) -> bool {
	if workspace_index_path_is_excluded(forward_path, exclude_paths) {
		return true
	}
	dir := filepath.dir(forward_path)
	for {
		if workspace_index_should_skip_dir(dir, exclude_paths) {
			return true
		}
		parent := filepath.dir(dir)
		if parent == dir || dir == "" {
			break
		}
		dir = parent
	}
	return false
}

@(private = "file")
workspace_index_default_cache_path :: proc(sorted_roots: []string, allocator: runtime.Allocator) -> string {
	base_dir := ""
	if xdg := os.get_env("XDG_CACHE_HOME", context.temp_allocator); xdg != "" {
		base_dir = xdg
	} else {
		when ODIN_OS == .Darwin {
			if home := os.get_env("HOME", context.temp_allocator); home != "" {
				base_dir, _ = filepath.join({home, "Library", "Caches"}, context.temp_allocator)
			}
		} else when ODIN_OS == .Windows {
			if local := os.get_env("LOCALAPPDATA", context.temp_allocator); local != "" {
				base_dir = local
			}
		}
	}
	if base_dir == "" {
		if tmp, err := os.temp_directory(context.temp_allocator); err == nil {
			base_dir = tmp
		} else {
			base_dir = "."
		}
	}

	h := u64(0xcbf29ce484222325)
	for root in sorted_roots {
		h = hash.fnv64a(transmute([]byte)root, h)
		h = hash.fnv64a([]byte{'\n'}, h)
	}

	filename := fmt.tprintf("index-v%d-%016x.bin", WORKSPACE_INDEX_CACHE_VERSION, h)
	joined, _ := filepath.join({base_dir, "ols", filename}, allocator)
	return joined
}

@(private = "file")
workspace_index_file_destroy :: proc(entry: Workspace_Index_File) {
	alloc := runtime.default_allocator()
	delete(entry.pkg_dir, alloc)
	for imp in entry.imports {
		delete(imp, alloc)
	}
	delete(entry.imports)
	for sym in entry.symbols {
		delete(sym.name, alloc)
	}
	delete(entry.symbols)
}

@(private = "file")
cached_external_collection_destroy :: proc(entry: Cached_External_Collection) {
	alloc := runtime.default_allocator()
	delete(entry.root_path, alloc)
	for a in entry.aliases {
		delete(a, alloc)
	}
	delete(entry.aliases)
}

@(private = "file")
cached_external_collections_map_destroy :: proc(m: ^map[string]Cached_External_Collection) {
	alloc := runtime.default_allocator()
	for k, entry in m^ {
		cached_external_collection_destroy(entry)
		delete(k, alloc)
	}
	delete(m^)
	m^ = {}
}

@(private = "file")
workspace_index_files_map_destroy :: proc(files: ^map[string]Workspace_Index_File) {
	alloc := runtime.default_allocator()
	for k, entry in files^ {
		workspace_index_file_destroy(entry)
		delete(k, alloc)
	}
	delete(files^)
	files^ = {}
}

@(private = "file")
workspace_index_reverse_map_destroy :: proc(m: ^map[string]map[string]struct{}) {
	alloc := runtime.default_allocator()
	for pkg_key, inner in m^ {
		for file_key in inner {
			delete(file_key, alloc)
		}
		delete(inner)
		delete(pkg_key, alloc)
	}
	delete(m^)
	m^ = {}
}

@(private = "file")
workspace_index_pkg_set_insert :: proc(m: ^map[string]map[string]struct{}, pkg_dir, norm_path: string) {
	alloc := runtime.default_allocator()
	if pkg_dir not_in m^ {
		new_set := make(map[string]struct{}, 4, alloc)
		key := strings.clone(pkg_dir, alloc)
		m^[key] = new_set
	}
	inner := &m^[pkg_dir]
	if norm_path not_in inner^ {
		inner^[strings.clone(norm_path, alloc)] = {}
	}
}

@(private = "file")
workspace_index_pkg_set_remove :: proc(m: ^map[string]map[string]struct{}, pkg_dir, norm_path: string) {
	alloc := runtime.default_allocator()
	if pkg_dir not_in m^ {
		return
	}
	inner := &m^[pkg_dir]
	for file_key in inner^ {
		if file_key == norm_path {
			delete_key(inner, file_key)
			delete(file_key, alloc)
			break
		}
	}
	if len(inner^) == 0 {
		for pkg_key in m^ {
			if pkg_key == pkg_dir {
				delete(m^[pkg_key])
				delete_key(m, pkg_key)
				delete(pkg_key, alloc)
				break
			}
		}
	}
}

@(private = "file")
workspace_index_remove_from_reverse_maps_locked :: proc(norm_path: string, entry: Workspace_Index_File) {
	if entry.ignored {
		return
	}
	workspace_index_pkg_set_remove(&workspace_index.files_by_pkg, entry.pkg_dir, norm_path)
	for imp_pkg in entry.imports {
		workspace_index_pkg_set_remove(&workspace_index.importers_by_pkg, imp_pkg, norm_path)
	}
}

@(private = "file")
workspace_index_add_to_reverse_maps_locked :: proc(norm_path: string, entry: Workspace_Index_File) {
	if entry.ignored {
		return
	}
	workspace_index_pkg_set_insert(&workspace_index.files_by_pkg, entry.pkg_dir, norm_path)
	for imp_pkg in entry.imports {
		workspace_index_pkg_set_insert(&workspace_index.importers_by_pkg, imp_pkg, norm_path)
	}
}

@(private = "file")
workspace_index_upsert_locked :: proc(norm_path: string, entry: Workspace_Index_File) {
	alloc := runtime.default_allocator()
	if old, exists := workspace_index.files[norm_path]; exists {
		workspace_index_remove_from_reverse_maps_locked(norm_path, old)
		workspace_index_file_destroy(old)
		workspace_index.files[norm_path] = entry
	} else {
		workspace_index.files[strings.clone(norm_path, alloc)] = entry
	}
	workspace_index_add_to_reverse_maps_locked(norm_path, entry)
}

@(private = "file")
workspace_index_resolve_import_path :: proc(
	file_dir, import_path: string,
	collections: map[string]string,
	allocator := context.temp_allocator,
) -> (string, bool) {
	if len(import_path) < 2 || import_path[0] != '"' || import_path[len(import_path) - 1] != '"' {
		return "", false
	}
	inner := import_path[1:len(import_path) - 1]
	if i := strings.index_byte(inner, ':'); i > 0 && i < len(inner) - 1 {
		collection := inner[:i]
		subpath := inner[i + 1:]
		dir, ok := collections[collection]
		if !ok {
			return "", false
		}
		full := path.join(elems = {dir, subpath}, allocator = allocator)
		return workspace_index_normalize_path(full, allocator), true
	}
	full := path.join(elems = {file_dir, inner}, allocator = allocator)
	return workspace_index_normalize_path(full, allocator), true
}

@(private = "file")
workspace_index_extract_imports_from_ast :: proc(
	file_dir: string,
	file: ast.File,
	collections: map[string]string,
) -> [dynamic]string {
	alloc := runtime.default_allocator()
	imports := make([dynamic]string, 0, alloc)
	if len(file.imports) == 0 {
		return imports
	}

	seen := make(map[string]struct{}, len(file.imports), context.temp_allocator)
	for imp in file.imports {
		if imp == nil do continue
		imported_pkg, ok := workspace_index_resolve_import_path(file_dir, imp.fullpath, collections, context.temp_allocator)
		if !ok || imported_pkg in seen do continue
		seen[imported_pkg] = {}
		append(&imports, strings.clone(imported_pkg, alloc))
	}
	return imports
}

@(private = "file")
workspace_index_extract_imports :: proc(
	file_dir, logical_path, src: string,
	collections: map[string]string,
) -> [dynamic]string {
	alloc := runtime.default_allocator()
	imports := make([dynamic]string, 0, alloc)
	if len(src) == 0 {
		return imports
	}

	seen := make(map[string]struct{}, 8, context.temp_allocator)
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

		imported_pkg, ok := workspace_index_resolve_import_path(file_dir, path_token.text, collections, context.temp_allocator)
		if !ok || imported_pkg in seen do continue
		seen[imported_pkg] = {}
		append(&imports, strings.clone(imported_pkg, alloc))
	}
	return imports
}

@(private = "file")
classify_value_decl_expr :: proc(expr: ^ast.Expr) -> SymbolKind {
	current := expr
	for current != nil {
		#partial switch e in current.derived {
		case ^ast.Paren_Expr:
			current = e.expr
			continue
		case ^ast.Distinct_Type:
			current = e.type
			continue
		case ^ast.Proc_Lit, ^ast.Proc_Type, ^ast.Proc_Group:
			return .Function
		case ^ast.Struct_Type, ^ast.Bit_Field_Type:
			return .Struct
		case ^ast.Enum_Type, ^ast.Union_Type:
			return .Enum
		case:
			return .Constant
		}
	}
	return .Constant
}

@(private = "file")
extract_private_flags_from_attrs :: proc(
	attributes: []^ast.Attribute,
	base_private: parser.Private_Flag,
) -> (private_file: bool, private_package: bool) {
	private := base_private
	for attribute in attributes {
		if attribute == nil do continue
		for elem in attribute.elems {
			ident, value, ok := unwrap_attr_elem(elem)
			if !ok do continue
			if ident.name != "private" do continue
			if value == nil {
				private = .Package
			} else if val, is_lit := value.derived.(^ast.Basic_Lit); is_lit {
				switch val.tok.text {
				case "\"file\"":
					private = .File
				case "\"package\"":
					private = .Package
				}
			} else {
				private = .Package
			}
		}
	}
	return private == .File, private == .Package
}

@(private = "file")
extract_symbols_from_stmts :: proc(
	stmts: []^ast.Stmt,
	src: string,
	base_private: parser.Private_Flag,
	foreign_attrs: []^ast.Attribute,
	out: ^[dynamic]Workspace_Index_Symbol,
) {
	alloc := runtime.default_allocator()
	for stmt in stmts {
		if stmt == nil do continue
		#partial switch s in stmt.derived {
		case ^ast.Value_Decl:
			merged_attrs := foreign_attrs
			if len(foreign_attrs) > 0 && len(s.attributes) > 0 {
				tmp := make([dynamic]^ast.Attribute, 0, len(foreign_attrs) + len(s.attributes), context.temp_allocator)
				append(&tmp, ..foreign_attrs)
				append(&tmp, ..s.attributes[:])
				merged_attrs = tmp[:]
			} else if len(s.attributes) > 0 {
				merged_attrs = s.attributes[:]
			}
			priv_file, priv_pkg := extract_private_flags_from_attrs(merged_attrs, base_private)
			for name_node, i in s.names {
				if name_node == nil do continue
				ident, is_ident := name_node.derived.(^ast.Ident)
				if !is_ident || ident.name == "" || ident.name == "_" do continue
				kind: SymbolKind
				if s.is_mutable || i >= len(s.values) {
					kind = .Variable
				} else {
					kind = classify_value_decl_expr(s.values[i])
				}
				append(out, Workspace_Index_Symbol{
					name            = strings.clone(ident.name, alloc),
					kind            = kind,
					range           = common.get_token_range(name_node^, src),
					private_file    = priv_file,
					private_package = priv_pkg,
				})
			}
		case ^ast.When_Stmt:
			if s.body != nil {
				if block, ok := s.body.derived.(^ast.Block_Stmt); ok {
					extract_symbols_from_stmts(block.stmts, src, base_private, foreign_attrs, out)
				}
			}
			if s.else_stmt != nil {
				#partial switch es in s.else_stmt.derived {
				case ^ast.Block_Stmt:
					extract_symbols_from_stmts(es.stmts, src, base_private, foreign_attrs, out)
				case ^ast.When_Stmt:
					nested := [1]^ast.Stmt{s.else_stmt}
					extract_symbols_from_stmts(nested[:], src, base_private, foreign_attrs, out)
				}
			}
		case ^ast.Foreign_Block_Decl:
			if s.body != nil {
				if block, ok := s.body.derived.(^ast.Block_Stmt); ok {
					merged := foreign_attrs
					if len(s.attributes) > 0 {
						tmp := make([dynamic]^ast.Attribute, 0, len(foreign_attrs) + len(s.attributes), context.temp_allocator)
						append(&tmp, ..foreign_attrs)
						append(&tmp, ..s.attributes[:])
						merged = tmp[:]
					}
					extract_symbols_from_stmts(block.stmts, src, base_private, merged, out)
				}
			}
		}
	}
}

extract_workspace_index_symbols :: proc(file: ast.File, src: string) -> [dynamic]Workspace_Index_Symbol {
	alloc := runtime.default_allocator()
	out := make([dynamic]Workspace_Index_Symbol, 0, alloc)
	file_tags := parser.parse_file_tags(file, context.temp_allocator)
	extract_symbols_from_stmts(file.decls[:], src, file_tags.private, nil, &out)
	return out
}

@(private = "file")
build_index_entry_from_source :: proc(
	norm_path: string,
	src: string,
	mtime_ns: i64,
	size: i64,
	collections: map[string]string,
	defines: map[string]string,
	profile_os: string,
	profile_arch: string,
	parse_arena: ^virtual.Arena,
) -> Workspace_Index_File {
	alloc := runtime.default_allocator()
	pkg_dir := workspace_index_normalize_path(filepath.dir(norm_path), context.temp_allocator)
	ignored := common.has_ignore_file_tag(src) ||
	           file_when_tags_exclude_with_profile(src, norm_path, defines, profile_os, profile_arch)

	entry := Workspace_Index_File{
		mtime_ns = mtime_ns,
		size     = size,
		pkg_dir  = strings.clone(pkg_dir, alloc),
		ignored  = ignored,
		imports  = make([dynamic]string, 0, alloc),
		symbols  = make([dynamic]Workspace_Index_Symbol, 0, alloc),
	}
	if ignored {
		return entry
	}

	parse_alloc := virtual.arena_allocator(parse_arena)
	prev_alloc := context.allocator
	prev_temp := context.temp_allocator
	defer {
		context.allocator = prev_alloc
		context.temp_allocator = prev_temp
	}
	context.allocator = parse_alloc
	context.temp_allocator = parse_alloc

	file := ast.File{
		fullpath = norm_path,
		src      = src,
	}
	p := parser.Parser{flags = {.Optional_Semicolons}}
	if parser.parse_file(&p, &file) && file.syntax_error_count == 0 {
		entry.imports = workspace_index_extract_imports_from_ast(pkg_dir, file, collections)
		entry.symbols = extract_workspace_index_symbols(file, src)
	} else {
		entry.imports = workspace_index_extract_imports(pkg_dir, norm_path, src, collections)
	}
	return entry
}

// --- Binary cache I/O (little-endian) ---

@(private = "file")
append_u32_le :: proc(buf: ^[dynamic]u8, v: u32) {
	append(buf, u8(v), u8(v >> 8), u8(v >> 16), u8(v >> 24))
}

@(private = "file")
append_i32_le :: proc(buf: ^[dynamic]u8, v: i32) {
	append_u32_le(buf, u32(v))
}

@(private = "file")
append_i64_le :: proc(buf: ^[dynamic]u8, v: i64) {
	u := u64(v)
	append(
		buf,
		u8(u), u8(u >> 8), u8(u >> 16), u8(u >> 24),
		u8(u >> 32), u8(u >> 40), u8(u >> 48), u8(u >> 56),
	)
}

@(private = "file")
append_str_le :: proc(buf: ^[dynamic]u8, s: string) {
	append_u32_le(buf, u32(len(s)))
	if len(s) > 0 {
		append(buf, ..transmute([]u8)s)
	}
}

@(private = "file")
read_u8 :: proc(data: []u8, pos: ^int) -> (u8, bool) {
	if pos^ + 1 > len(data) do return 0, false
	v := data[pos^]
	pos^ += 1
	return v, true
}

@(private = "file")
read_u32_le :: proc(data: []u8, pos: ^int) -> (u32, bool) {
	if pos^ + 4 > len(data) do return 0, false
	i := pos^
	v := u32(data[i]) | (u32(data[i + 1]) << 8) | (u32(data[i + 2]) << 16) | (u32(data[i + 3]) << 24)
	pos^ += 4
	return v, true
}

@(private = "file")
read_i32_le :: proc(data: []u8, pos: ^int) -> (i32, bool) {
	u, ok := read_u32_le(data, pos)
	return i32(u), ok
}

@(private = "file")
read_i64_le :: proc(data: []u8, pos: ^int) -> (i64, bool) {
	if pos^ + 8 > len(data) do return 0, false
	i := pos^
	u := u64(data[i]) |
	     (u64(data[i + 1]) << 8) |
	     (u64(data[i + 2]) << 16) |
	     (u64(data[i + 3]) << 24) |
	     (u64(data[i + 4]) << 32) |
	     (u64(data[i + 5]) << 40) |
	     (u64(data[i + 6]) << 48) |
	     (u64(data[i + 7]) << 56)
	pos^ += 8
	return i64(u), true
}

@(private = "file")
read_str_le :: proc(data: []u8, pos: ^int, allocator: runtime.Allocator) -> (string, bool) {
	n, ok := read_u32_le(data, pos)
	if !ok do return "", false
	if int(n) < 0 || int(n) > len(data) - pos^ do return "", false
	if n == 0 do return strings.clone("", allocator), true
	s := strings.clone(string(data[pos^:pos^ + int(n)]), allocator)
	pos^ += int(n)
	return s, true
}

@(private = "file")
workspace_index_load_cache :: proc(cache_path: string) -> (
	map[string]Workspace_Index_File,
	map[string]Cached_External_Collection,
	bool,
) {
	alloc := runtime.default_allocator()
	result := make(map[string]Workspace_Index_File, 0, alloc)
	ext_collections := make(map[string]Cached_External_Collection, 0, alloc)
	if cache_path == "" {
		return result, ext_collections, false
	}

	data, err := os.read_entire_file(cache_path, alloc)
	if err != nil {
		return result, ext_collections, false
	}
	defer delete(data, alloc)

	if len(data) < 16 {
		return result, ext_collections, false
	}
	if string(data[:4]) != WORKSPACE_INDEX_CACHE_MAGIC {
		return result, ext_collections, false
	}

	pos := 4
	version, ok := read_u32_le(data, &pos)
	if !ok || version != WORKSPACE_INDEX_CACHE_VERSION {
		return result, ext_collections, false
	}
	file_count, count_ok := read_u32_le(data, &pos)
	if !count_ok {
		return result, ext_collections, false
	}

	for _ in 0 ..< file_count {
		file_path, path_ok := read_str_le(data, &pos, alloc)
		if !path_ok {
			workspace_index_files_map_destroy(&result)
			cached_external_collections_map_destroy(&ext_collections)
			return make(map[string]Workspace_Index_File, 0, alloc), make(map[string]Cached_External_Collection, 0, alloc), false
		}
		mtime_ns, mtime_ok := read_i64_le(data, &pos)
		size, size_ok := read_i64_le(data, &pos)
		pkg_dir, pkg_ok := read_str_le(data, &pos, alloc)
		ignored_byte, ign_ok := read_u8(data, &pos)
		import_count, imp_count_ok := read_u32_le(data, &pos)
		if !mtime_ok || !size_ok || !pkg_ok || !ign_ok || !imp_count_ok {
			delete(file_path, alloc)
			delete(pkg_dir, alloc)
			workspace_index_files_map_destroy(&result)
			cached_external_collections_map_destroy(&ext_collections)
			return make(map[string]Workspace_Index_File, 0, alloc), make(map[string]Cached_External_Collection, 0, alloc), false
		}

		entry := Workspace_Index_File{
			mtime_ns = mtime_ns,
			size     = size,
			pkg_dir  = pkg_dir,
			ignored  = ignored_byte != 0,
			imports  = make([dynamic]string, 0, int(min(import_count, 256)), alloc),
			symbols  = make([dynamic]Workspace_Index_Symbol, 0, alloc),
		}

		bad := false
		for _ in 0 ..< import_count {
			imp, imp_ok := read_str_le(data, &pos, alloc)
			if !imp_ok {
				bad = true
				break
			}
			append(&entry.imports, imp)
		}

		symbol_count: u32
		if !bad {
			sym_ok: bool
			symbol_count, sym_ok = read_u32_le(data, &pos)
			if !sym_ok {
				bad = true
			}
		}

		if !bad {
			for _ in 0 ..< symbol_count {
				name, n_ok := read_str_le(data, &pos, alloc)
				if !n_ok {
					bad = true
					break
				}
				kind_u32, k_ok := read_u32_le(data, &pos)
				sl, sl_ok := read_i32_le(data, &pos)
				sc, sc_ok := read_i32_le(data, &pos)
				el, el_ok := read_i32_le(data, &pos)
				ec, ec_ok := read_i32_le(data, &pos)
				flags, f_ok := read_u8(data, &pos)
				if !k_ok || !sl_ok || !sc_ok || !el_ok || !ec_ok || !f_ok {
					delete(name, alloc)
					bad = true
					break
				}
				append(&entry.symbols, Workspace_Index_Symbol{
					name = name,
					kind = SymbolKind(kind_u32),
					range = {
						start = {line = int(sl), character = int(sc)},
						end   = {line = int(el), character = int(ec)},
					},
					private_file    = (flags & 1) != 0,
					private_package = (flags & 2) != 0,
				})
			}
		}

		if bad {
			workspace_index_file_destroy(entry)
			delete(file_path, alloc)
			workspace_index_files_map_destroy(&result)
			cached_external_collections_map_destroy(&ext_collections)
			return make(map[string]Workspace_Index_File, 0, alloc), make(map[string]Cached_External_Collection, 0, alloc), false
		}

		if old, exists := result[file_path]; exists {
			workspace_index_file_destroy(old)
			result[file_path] = entry
			delete(file_path, alloc)
		} else {
			result[file_path] = entry
		}
	}

	ext_count, ext_count_ok := read_u32_le(data, &pos)
	if !ext_count_ok {
		workspace_index_files_map_destroy(&result)
		cached_external_collections_map_destroy(&ext_collections)
		return make(map[string]Workspace_Index_File, 0, alloc), make(map[string]Cached_External_Collection, 0, alloc), false
	}

	for _ in 0 ..< ext_count {
		col_name, name_ok := read_str_le(data, &pos, alloc)
		if !name_ok {
			workspace_index_files_map_destroy(&result)
			cached_external_collections_map_destroy(&ext_collections)
			return make(map[string]Workspace_Index_File, 0, alloc), make(map[string]Cached_External_Collection, 0, alloc), false
		}
		root_path, root_ok := read_str_le(data, &pos, alloc)
		root_mtime_ns, mtime_ok := read_i64_le(data, &pos)
		alias_count, alias_count_ok := read_u32_le(data, &pos)
		if !root_ok || !mtime_ok || !alias_count_ok {
			delete(col_name, alloc)
			delete(root_path, alloc)
			workspace_index_files_map_destroy(&result)
			cached_external_collections_map_destroy(&ext_collections)
			return make(map[string]Workspace_Index_File, 0, alloc), make(map[string]Cached_External_Collection, 0, alloc), false
		}

		ext_entry := Cached_External_Collection{
			root_path     = root_path,
			root_mtime_ns = root_mtime_ns,
			aliases       = make([dynamic]string, 0, int(min(alias_count, 512)), alloc),
		}
		bad := false
		for _ in 0 ..< alias_count {
			a, a_ok := read_str_le(data, &pos, alloc)
			if !a_ok {
				bad = true
				break
			}
			append(&ext_entry.aliases, a)
		}
		if bad {
			cached_external_collection_destroy(ext_entry)
			delete(col_name, alloc)
			workspace_index_files_map_destroy(&result)
			cached_external_collections_map_destroy(&ext_collections)
			return make(map[string]Workspace_Index_File, 0, alloc), make(map[string]Cached_External_Collection, 0, alloc), false
		}

		if old, exists := ext_collections[col_name]; exists {
			cached_external_collection_destroy(old)
			ext_collections[col_name] = ext_entry
			delete(col_name, alloc)
		} else {
			ext_collections[col_name] = ext_entry
		}
	}

	if pos != len(data) {
		workspace_index_files_map_destroy(&result)
		cached_external_collections_map_destroy(&ext_collections)
		return make(map[string]Workspace_Index_File, 0, alloc), make(map[string]Cached_External_Collection, 0, alloc), false
	}
	return result, ext_collections, true
}

@(private = "file")
workspace_index_save_cache :: proc(
	cache_path: string,
	files: map[string]Workspace_Index_File,
	ext_collections: map[string]Cached_External_Collection,
) -> bool {
	if cache_path == "" {
		return false
	}
	alloc := runtime.default_allocator()
	parent := filepath.dir(cache_path)
	if parent != "" && parent != "." {
		_ = os.make_directory_all(parent)
	}

	buf := make([dynamic]u8, 0, 1024 + len(files) * 64 + len(ext_collections) * 64, alloc)
	defer delete(buf)

	append(&buf, ..transmute([]u8)string(WORKSPACE_INDEX_CACHE_MAGIC))
	append_u32_le(&buf, WORKSPACE_INDEX_CACHE_VERSION)
	append_u32_le(&buf, u32(len(files)))

	for file_path, entry in files {
		append_str_le(&buf, file_path)
		append_i64_le(&buf, entry.mtime_ns)
		append_i64_le(&buf, entry.size)
		append_str_le(&buf, entry.pkg_dir)
		append(&buf, entry.ignored ? u8(1) : u8(0))
		append_u32_le(&buf, u32(len(entry.imports)))
		for imp in entry.imports {
			append_str_le(&buf, imp)
		}
		append_u32_le(&buf, u32(len(entry.symbols)))
		for sym in entry.symbols {
			append_str_le(&buf, sym.name)
			append_u32_le(&buf, u32(sym.kind))
			append_i32_le(&buf, i32(sym.range.start.line))
			append_i32_le(&buf, i32(sym.range.start.character))
			append_i32_le(&buf, i32(sym.range.end.line))
			append_i32_le(&buf, i32(sym.range.end.character))
			flags := u8(0)
			if sym.private_file do flags |= 1
			if sym.private_package do flags |= 2
			append(&buf, flags)
		}
	}

	append_u32_le(&buf, u32(len(ext_collections)))
	for col_name, ext_entry in ext_collections {
		append_str_le(&buf, col_name)
		append_str_le(&buf, ext_entry.root_path)
		append_i64_le(&buf, ext_entry.root_mtime_ns)
		append_u32_le(&buf, u32(len(ext_entry.aliases)))
		for a in ext_entry.aliases {
			append_str_le(&buf, a)
		}
	}

	tmp_path := fmt.tprintf("%s.tmp.%d", cache_path, os.get_pid())
	if os.write_entire_file(tmp_path, buf[:]) != nil {
		_ = os.remove(tmp_path)
		return false
	}
	if os.rename(tmp_path, cache_path) != nil {
		_ = os.remove(tmp_path)
		return false
	}
	return true
}

@(private = "file")
workspace_index_stat_mtime_ns :: proc(dir_path: string) -> (i64, bool) {
	fi, err := os.stat(dir_path, context.temp_allocator)
	if err != nil {
		return -1, false
	}
	return time.to_unix_nanoseconds(fi.modification_time), true
}

@(private = "file")
workspace_index_compute_package_aliases :: proc(
	roots: []string,
	collections: map[string]string,
	exclude_paths: []string,
	indexed_files: map[string]Workspace_Index_File,
	cached_ext: map[string]Cached_External_Collection,
	defines: map[string]string,
	profile_os: string,
	profile_arch: string,
) -> (
	map[string][dynamic]string,
	map[string]Cached_External_Collection,
	bool,
	bool,
) {
	alloc := runtime.default_allocator()
	aliases := make(map[string][dynamic]string, len(collections), alloc)
	next_ext := make(map[string]Cached_External_Collection, len(cached_ext), alloc)
	ext_dirty := false

	destroy_aliases := proc(m: ^map[string][dynamic]string) {
		a := runtime.default_allocator()
		for k, arr in m^ {
			for s in arr do delete(s, a)
			delete(arr)
			delete(k, a)
		}
		delete(m^)
		m^ = {}
	}

	for collection_name, collection_path in collections {
		if intrinsics.atomic_load(&workspace_index.stop_requested) {
			destroy_aliases(&aliases)
			cached_external_collections_map_destroy(&next_ext)
			return {}, {}, false, false
		}

		norm_col := workspace_index_normalize_path(collection_path, context.temp_allocator)
		resolved_col := ""
		if resolved, err := filepath.abs(collection_path, context.temp_allocator); err == nil {
			resolved_col = workspace_index_normalize_path(resolved, context.temp_allocator)
		}

		in_workspace := false
		for root in roots {
			if path_is_within_root(norm_col, root) || (resolved_col != "" && path_is_within_root(resolved_col, root)) {
				in_workspace = true
				break
			}
		}

		seen_pkgs := make(map[string]struct{}, 16, context.temp_allocator)
		if in_workspace {
			for _, entry in indexed_files {
				if entry.ignored || entry.pkg_dir in seen_pkgs {
					continue
				}
				if !path_is_within_root(entry.pkg_dir, norm_col) &&
				   (resolved_col == "" || !path_is_within_root(entry.pkg_dir, resolved_col)) {
					continue
				}
				seen_pkgs[entry.pkg_dir] = {}
				if rel, ok := relative_package_path(norm_col, resolved_col, entry.pkg_dir, context.temp_allocator); ok {
					forward_pkg, _ := filepath.replace_separators(rel, '/', context.temp_allocator)
					if collection_name not_in aliases {
						aliases[strings.clone(collection_name, alloc)] = make([dynamic]string, 0, alloc)
					}
					arr := &aliases[collection_name]
					append(arr, strings.clone(forward_pkg, alloc))
				}
			}
			continue
		}

		root_mtime_ns, stat_ok := workspace_index_stat_mtime_ns(collection_path)
		if prev, found := cached_ext[collection_name]; found &&
		   stat_ok &&
		   prev.root_path == norm_col &&
		   prev.root_mtime_ns == root_mtime_ns {
			reused_ext := make([dynamic]string, 0, len(prev.aliases), alloc)
			reused_out := make([dynamic]string, 0, len(prev.aliases), alloc)
			for a in prev.aliases {
				append(&reused_ext, strings.clone(a, alloc))
				append(&reused_out, strings.clone(a, alloc))
			}
			next_ext[strings.clone(collection_name, alloc)] = Cached_External_Collection{
				root_path     = strings.clone(norm_col, alloc),
				root_mtime_ns = root_mtime_ns,
				aliases       = reused_ext,
			}
			if len(reused_out) > 0 {
				aliases[strings.clone(collection_name, alloc)] = reused_out
			} else {
				delete(reused_out)
			}
			continue
		}

		ext_dirty = true
		ext_list := make([dynamic]string, 0, alloc)
		physical_col, _ := os.get_absolute_path(collection_path, context.temp_allocator)
		norm_physical_col := workspace_index_normalize_path(physical_col, context.temp_allocator) if physical_col != "" else ""

		w := os.walker_create(collection_path)
		for info in os.walker_walk(&w) {
			if intrinsics.atomic_load(&workspace_index.stop_requested) {
				os.walker_destroy(&w)
				for s in ext_list do delete(s, alloc)
				delete(ext_list)
				destroy_aliases(&aliases)
				cached_external_collections_map_destroy(&next_ext)
				return {}, {}, false, false
			}
			logical_path := workspace_index_normalize_path(info.fullpath, context.temp_allocator)
			if norm_physical_col != "" && strings.has_prefix(logical_path, norm_physical_col) &&
			   len(logical_path) > len(norm_physical_col) && logical_path[len(norm_physical_col)] == '/' {
				logical_path = fmt.tprintf("%s%s", norm_col, logical_path[len(norm_physical_col):])
			}
			if info.type == .Directory {
				if workspace_index_is_hidden_dir_name(info.name) ||
				   workspace_index_dir_name_blacklisted(info.name) ||
				   workspace_index_path_is_excluded(logical_path, exclude_paths) {
					os.walker_skip_dir(&w)
				}
				continue
			}
			if filepath.ext(info.name) != ".odin" do continue

			if workspace_index_path_is_excluded(logical_path, exclude_paths) do continue

			dir := filepath.dir(info.fullpath)
			if dir in seen_pkgs do continue
			if data, err := os.read_entire_file(info.fullpath, alloc); err == nil {
				ignored := common.has_ignore_file_tag(string(data)) ||
				           file_when_tags_exclude_with_profile(string(data), info.fullpath, defines, profile_os, profile_arch)
				delete(data, alloc)
				if ignored do continue
			}
			seen_pkgs[strings.clone(dir, context.temp_allocator)] = {}
			if rel, ok := relative_package_path(collection_path, resolved_col, dir, context.temp_allocator); ok {
				forward_pkg, _ := filepath.replace_separators(rel, '/', context.temp_allocator)
				if collection_name not_in aliases {
					aliases[strings.clone(collection_name, alloc)] = make([dynamic]string, 0, alloc)
				}
				arr := &aliases[collection_name]
				append(arr, strings.clone(forward_pkg, alloc))
				append(&ext_list, strings.clone(forward_pkg, alloc))
			}
		}
		os.walker_destroy(&w)

		if stat_ok {
			next_ext[strings.clone(collection_name, alloc)] = Cached_External_Collection{
				root_path     = strings.clone(norm_col, alloc),
				root_mtime_ns = root_mtime_ns,
				aliases       = ext_list,
			}
		} else {
			for s in ext_list do delete(s, alloc)
			delete(ext_list)
		}
	}

	if !ext_dirty {
		if len(cached_ext) != len(next_ext) {
			ext_dirty = true
		} else {
			for k in cached_ext {
				if k not_in next_ext {
					ext_dirty = true
					break
				}
			}
		}
	}

	return aliases, next_ext, ext_dirty, true
}

@(private = "file")
workspace_index_parse_worker :: proc(t: ^thread.Thread) {
	job := cast(^Parse_Job_Context)t.data
	defer intrinsics.atomic_sub(&job.active_workers, 1)
	defer free_all(context.temp_allocator)

	alloc := runtime.default_allocator()
	parse_arena: virtual.Arena
	if virtual.arena_init_growing(&parse_arena) != nil {
		return
	}
	defer virtual.arena_destroy(&parse_arena)

	total := len(job.to_parse)
	for {
		if intrinsics.atomic_load(&workspace_index.stop_requested) {
			return
		}
		slot := intrinsics.atomic_add(&job.next_idx, 1)
		if slot >= total {
			return
		}
		d := job.discovered[job.to_parse[slot]]
		data, err := os.read_entire_file(d.fullpath, alloc)
		if err != nil {
			intrinsics.atomic_add(&job.completed, 1)
			continue
		}
		virtual.arena_free_all(&parse_arena)
		entry := build_index_entry_from_source(
			d.norm_path,
			string(data),
			d.mtime_ns,
			d.size,
			job.collections,
			job.defines,
			job.profile_os,
			job.profile_arch,
			&parse_arena,
		)
		delete(data, alloc)

		job.results[slot] = entry
		job.ok_flags[slot] = true
		intrinsics.atomic_add(&job.completed, 1)
	}
}

@(private = "file")
workspace_index_snapshot_destroy :: proc(snapshot: ^Workspace_Index_Snapshot) {
	alloc := runtime.default_allocator()
	for r in snapshot.roots do delete(r, alloc)
	delete(snapshot.roots)
	for k, v in snapshot.collections {
		delete(k, alloc)
		delete(v, alloc)
	}
	delete(snapshot.collections)
	for e in snapshot.exclude_path do delete(e, alloc)
	delete(snapshot.exclude_path)
	for k, v in snapshot.defines {
		delete(k, alloc)
		delete(v, alloc)
	}
	delete(snapshot.defines)
	delete(snapshot.profile_os, alloc)
	delete(snapshot.profile_arch, alloc)
	delete(snapshot.cache_path, alloc)
	free(snapshot, alloc)
}

@(private = "file")
workspace_index_worker :: proc(raw: rawptr) {
	snapshot := cast(^Workspace_Index_Snapshot)raw
	defer workspace_index_snapshot_destroy(snapshot)
	defer free_all(context.temp_allocator)

	alloc := runtime.default_allocator()
	emit_progress := snapshot.progress && snapshot.writer != nil
	progress_started := false
	if emit_progress {
		progress_create(WORKSPACE_INDEX_PROGRESS_TOKEN, snapshot.writer)
		progress_begin(WORKSPACE_INDEX_PROGRESS_TOKEN, "Indexing workspace", "Scanning files", 0, snapshot.writer)
		progress_started = true
	}
	defer if progress_started {
		progress_end(WORKSPACE_INDEX_PROGRESS_TOKEN, "Workspace index ready", snapshot.writer)
	}

	next_files, cached_ext, cache_loaded := workspace_index_load_cache(snapshot.cache_path)
	defer workspace_index_files_map_destroy(&next_files)
	defer cached_external_collections_map_destroy(&cached_ext)
	cache_dirty := !cache_loaded

	discovered := make([dynamic]Discovered_Odin_File, 0, 256, context.temp_allocator)
	seen_paths := make(map[string]struct{}, 256, context.temp_allocator)

	for root in snapshot.roots {
		if intrinsics.atomic_load(&workspace_index.stop_requested) {
			return
		}
		physical_root, _ := os.get_absolute_path(root, context.temp_allocator)
		w := os.walker_create(root)
		for info in os.walker_walk(&w) {
			if intrinsics.atomic_load(&workspace_index.stop_requested) {
				os.walker_destroy(&w)
				return
			}
			logical_path := info.fullpath
			if physical_root != "" && strings.has_prefix(info.fullpath, physical_root) &&
			   len(info.fullpath) > len(physical_root) && info.fullpath[len(physical_root)] == '/' {
				logical_path = fmt.tprintf("%s%s", root, info.fullpath[len(physical_root):])
			}
			if info.type == .Directory {
				norm_dir := workspace_index_normalize_path(logical_path, context.temp_allocator)
				if workspace_index_should_skip_dir(norm_dir, snapshot.exclude_path[:]) {
					os.walker_skip_dir(&w)
				}
				continue
			}
			if info.fullpath == "" || !strings.has_suffix(info.name, ".odin") {
				continue
			}
			norm_path := workspace_index_normalize_path(logical_path, context.temp_allocator)
			if workspace_index_path_is_excluded(norm_path, snapshot.exclude_path[:]) {
				continue
			}
			if norm_path in seen_paths {
				continue
			}
			seen_paths[strings.clone(norm_path, context.temp_allocator)] = {}
			append(&discovered, Discovered_Odin_File{
				fullpath  = strings.clone(info.fullpath, context.temp_allocator),
				norm_path = strings.clone(norm_path, context.temp_allocator),
				mtime_ns  = time.to_unix_nanoseconds(info.modification_time),
				size      = info.size,
			})
		}
		os.walker_destroy(&w)
	}

	if intrinsics.atomic_load(&workspace_index.stop_requested) {
		return
	}

	// Prune deleted files.
	stale_keys := make([dynamic]string, 0, context.temp_allocator)
	for k in next_files {
		if k not_in seen_paths {
			append(&stale_keys, k)
		}
	}
	if len(stale_keys) > 0 {
		cache_dirty = true
	}
	for k in stale_keys {
		if entry, ok := next_files[k]; ok {
			workspace_index_file_destroy(entry)
			delete_key(&next_files, k)
			delete(k, alloc)
		}
	}

	to_parse := make([dynamic]int, 0, len(discovered), context.temp_allocator)
	for d, i in discovered {
		if cached, exists := next_files[d.norm_path]; exists &&
		   cached.mtime_ns == d.mtime_ns && cached.size == d.size {
			continue
		}
		append(&to_parse, i)
	}

	total_to_parse := len(to_parse)
	if total_to_parse > 0 {
		cache_dirty = true
		results := make([]Workspace_Index_File, total_to_parse, alloc)
		ok_flags := make([]bool, total_to_parse, alloc)
		defer {
			for i in 0 ..< total_to_parse {
				if ok_flags[i] {
					workspace_index_file_destroy(results[i])
				}
			}
			delete(results, alloc)
			delete(ok_flags, alloc)
		}

		num_workers := min(8, max(1, os.get_processor_core_count()))
		if total_to_parse < 16 || num_workers == 1 {
			parse_arena: virtual.Arena
			if virtual.arena_init_growing(&parse_arena) != nil {
				return
			}
			defer virtual.arena_destroy(&parse_arena)

			for disc_idx, slot in to_parse {
				if intrinsics.atomic_load(&workspace_index.stop_requested) {
					return
				}
				if emit_progress && (slot == 0 || (slot % 200) == 0) {
					pct := (slot * 100) / total_to_parse
					progress_report(WORKSPACE_INDEX_PROGRESS_TOKEN, fmt.tprintf("Indexed %d/%d files", slot, total_to_parse), pct, snapshot.writer)
				}
				d := discovered[disc_idx]
				data, err := os.read_entire_file(d.fullpath, alloc)
				if err != nil {
					continue
				}
				virtual.arena_free_all(&parse_arena)
				results[slot] = build_index_entry_from_source(
					d.norm_path,
					string(data),
					d.mtime_ns,
					d.size,
					snapshot.collections,
					snapshot.defines,
					snapshot.profile_os,
					snapshot.profile_arch,
					&parse_arena,
				)
				delete(data, alloc)
				ok_flags[slot] = true
			}
		} else {
			worker_count := min(num_workers, total_to_parse)
			job_ctx := Parse_Job_Context{
				discovered   = discovered[:],
				to_parse     = to_parse[:],
				results      = results,
				ok_flags     = ok_flags,
				collections  = snapshot.collections,
				defines      = snapshot.defines,
				profile_os   = snapshot.profile_os,
				profile_arch = snapshot.profile_arch,
			}

			workers := make([dynamic]^thread.Thread, 0, worker_count, context.temp_allocator)
			for _ in 0 ..< worker_count {
				t := thread.create(workspace_index_parse_worker)
				if t == nil {
					continue
				}
				t.data = cast(rawptr)&job_ctx
				intrinsics.atomic_add(&job_ctx.active_workers, 1)
				append(&workers, t)
				thread.start(t)
			}

			if len(workers) == 0 {
				// Fall back inline if thread creation failed.
				parse_arena: virtual.Arena
				if virtual.arena_init_growing(&parse_arena) != nil {
					return
				}
				defer virtual.arena_destroy(&parse_arena)

				for disc_idx, slot in to_parse {
					if intrinsics.atomic_load(&workspace_index.stop_requested) {
						return
					}
					d := discovered[disc_idx]
					data, err := os.read_entire_file(d.fullpath, alloc)
					if err != nil {
						continue
					}
					virtual.arena_free_all(&parse_arena)
					results[slot] = build_index_entry_from_source(
						d.norm_path,
						string(data),
						d.mtime_ns,
						d.size,
						snapshot.collections,
						snapshot.defines,
						snapshot.profile_os,
						snapshot.profile_arch,
						&parse_arena,
					)
					delete(data, alloc)
					ok_flags[slot] = true
				}
			} else {
				if emit_progress {
					last_reported := -1
					for {
						done := intrinsics.atomic_load(&job_ctx.completed)
						active := intrinsics.atomic_load(&job_ctx.active_workers)
						if done != last_reported && (last_reported < 0 || done - last_reported >= 200 || done >= total_to_parse) {
							pct := (done * 100) / total_to_parse
							progress_report(WORKSPACE_INDEX_PROGRESS_TOKEN, fmt.tprintf("Indexed %d/%d files", done, total_to_parse), pct, snapshot.writer)
							last_reported = done
						}
						if active <= 0 || done >= total_to_parse || intrinsics.atomic_load(&workspace_index.stop_requested) {
							break
						}
						time.sleep(20 * time.Millisecond)
					}
				}

				for w in workers {
					thread.join(w)
					thread.destroy(w)
				}
			}
		}

		if intrinsics.atomic_load(&workspace_index.stop_requested) {
			return
		}

		for disc_idx, slot in to_parse {
			if !ok_flags[slot] {
				continue
			}
			d := discovered[disc_idx]
			entry := results[slot]
			ok_flags[slot] = false
			if old, exists := next_files[d.norm_path]; exists {
				workspace_index_file_destroy(old)
				next_files[d.norm_path] = entry
			} else {
				next_files[strings.clone(d.norm_path, alloc)] = entry
			}
		}
	}

	if intrinsics.atomic_load(&workspace_index.stop_requested) {
		return
	}

	// Derive workspace-contained collection aliases from next_files and reuse/refresh cached external collections.
	aliases, next_ext, ext_dirty, aliases_ok := workspace_index_compute_package_aliases(
		snapshot.roots[:],
		snapshot.collections,
		snapshot.exclude_path[:],
		next_files,
		cached_ext,
		snapshot.defines,
		snapshot.profile_os,
		snapshot.profile_arch,
	)
	defer cached_external_collections_map_destroy(&next_ext)
	if !aliases_ok || intrinsics.atomic_load(&workspace_index.stop_requested) {
		if aliases_ok {
			for k, arr in aliases {
				for s in arr do delete(s, alloc)
				delete(arr)
				delete(k, alloc)
			}
			delete(aliases)
		}
		return
	}
	if ext_dirty {
		cache_dirty = true
	}

	// Save persistent cache only when something changed.
	if cache_dirty {
		_ = workspace_index_save_cache(snapshot.cache_path, next_files, next_ext)
	}

	// Merge into global workspace_index, preserving live AST updates made while scanning.
	sync.rw_mutex_lock(&workspace_index.mutex)
	for k, entry in next_files {
		if _, already_live := workspace_index.files[k]; already_live {
			workspace_index_file_destroy(entry)
			delete(k, alloc)
			continue
		}
		workspace_index.files[k] = entry
		workspace_index_add_to_reverse_maps_locked(k, entry)
	}
	delete(next_files)
	next_files = {}
	sync.rw_mutex_unlock(&workspace_index.mutex)

	if !intrinsics.atomic_load(&workspace_index.stop_requested) {
		set_pending_package_aliases(aliases)
		intrinsics.atomic_store(&workspace_index.ready, true)
	} else {
		for k, arr in aliases {
			for s in arr do delete(s, alloc)
			delete(arr)
			delete(k, alloc)
		}
		delete(aliases)
	}
}

workspace_index_start_background :: proc(config: ^common.Config, writer: ^Writer) {
	if config == nil {
		return
	}

	workspace_index_shutdown()

	alloc := runtime.default_allocator()
	snapshot := new(Workspace_Index_Snapshot, alloc)
	snapshot.roots = make([dynamic]string, 0, len(config.workspace_folders), alloc)
	for folder in config.workspace_folders {
		if uri, ok := common.parse_uri(folder.uri, context.temp_allocator); ok && uri.path != "" {
			norm := workspace_index_normalize_path(uri.path, alloc)
			append(&snapshot.roots, norm)
		}
	}
	slice.sort(snapshot.roots[:])

	snapshot.collections = make(map[string]string, len(config.collections), alloc)
	for k, v in config.collections {
		snapshot.collections[strings.clone(k, alloc)] = strings.clone(v, alloc)
	}

	snapshot.exclude_path = make([dynamic]string, 0, len(config.profile.exclude_path), alloc)
	for e in config.profile.exclude_path {
		append(&snapshot.exclude_path, strings.clone(e, alloc))
	}

	snapshot.defines = make(map[string]string, len(config.profile.defines), alloc)
	for k, v in config.profile.defines {
		snapshot.defines[strings.clone(k, alloc)] = strings.clone(v, alloc)
	}

	snapshot.skip_hidden = config.enable_auto_import_skip_hidden_paths
	snapshot.progress = config.work_done_progress
	snapshot.profile_os = strings.clone(config.profile.os, alloc)
	snapshot.profile_arch = strings.clone(config.profile.arch, alloc)
	snapshot.writer = writer

	if workspace_index.cache_path_override != "" {
		snapshot.cache_path = strings.clone(workspace_index.cache_path_override, alloc)
	} else {
		snapshot.cache_path = workspace_index_default_cache_path(snapshot.roots[:], alloc)
	}

	intrinsics.atomic_store(&workspace_index.stop_requested, false)
	intrinsics.atomic_store(&workspace_index.ready, false)

	sync.rw_mutex_lock(&workspace_index.mutex)
	if workspace_index.files == nil {
		workspace_index.files = make(map[string]Workspace_Index_File, 0, alloc)
	}
	if workspace_index.files_by_pkg == nil {
		workspace_index.files_by_pkg = make(map[string]map[string]struct{}, 0, alloc)
	}
	if workspace_index.importers_by_pkg == nil {
		workspace_index.importers_by_pkg = make(map[string]map[string]struct{}, 0, alloc)
	}
	sync.rw_mutex_unlock(&workspace_index.mutex)

	workspace_index.bg_thread = thread.create_and_start_with_data(cast(rawptr)snapshot, workspace_index_worker)
}

workspace_index_shutdown :: proc() {
	intrinsics.atomic_store(&workspace_index.stop_requested, true)
	if workspace_index.bg_thread != nil {
		thread.join(workspace_index.bg_thread)
		thread.destroy(workspace_index.bg_thread)
		workspace_index.bg_thread = nil
	}
	intrinsics.atomic_store(&workspace_index.ready, false)

	sync.rw_mutex_lock(&workspace_index.mutex)
	workspace_index_files_map_destroy(&workspace_index.files)
	workspace_index_reverse_map_destroy(&workspace_index.files_by_pkg)
	workspace_index_reverse_map_destroy(&workspace_index.importers_by_pkg)
	sync.rw_mutex_unlock(&workspace_index.mutex)

	clear_pending_package_aliases()
}

workspace_index_is_ready :: proc() -> bool {
	return intrinsics.atomic_load(&workspace_index.ready)
}

workspace_index_has_entries :: proc() -> bool {
	if intrinsics.atomic_load(&workspace_index.ready) {
		return true
	}
	sync.rw_mutex_shared_lock(&workspace_index.mutex)
	defer sync.rw_mutex_shared_unlock(&workspace_index.mutex)
	return len(workspace_index.files) > 0
}

workspace_index_update_file_from_ast :: proc(fullpath: string, file: ast.File, text: string, config: ^common.Config) {
	if fullpath == "" || !strings.has_suffix(fullpath, ".odin") {
		return
	}
	norm_path := workspace_index_normalize_path(fullpath, context.temp_allocator)
	if config != nil && workspace_index_should_skip_file(norm_path, config.profile.exclude_path[:]) {
		workspace_index_remove_file(norm_path)
		return
	}

	alloc := runtime.default_allocator()
	pkg_dir := workspace_index_normalize_path(filepath.dir(norm_path), context.temp_allocator)
	ignored := common.has_ignore_file_tag(text)
	if !ignored {
		if config != nil {
			ignored = file_when_tags_exclude_with_profile(text, norm_path, config.profile.defines, config.profile.os, config.profile.arch)
		} else {
			ignored = file_when_tags_exclude(text, norm_path)
		}
	}

	entry := Workspace_Index_File{
		mtime_ns = -1,
		size     = -1,
		pkg_dir  = strings.clone(pkg_dir, alloc),
		ignored  = ignored,
		imports  = make([dynamic]string, 0, alloc),
		symbols  = make([dynamic]Workspace_Index_Symbol, 0, alloc),
	}
	if !ignored {
		if config != nil {
			entry.imports = workspace_index_extract_imports(pkg_dir, norm_path, text, config.collections)
		} else {
			entry.imports = workspace_index_extract_imports(pkg_dir, norm_path, text, nil)
		}
		entry.symbols = extract_workspace_index_symbols(file, text)
	}

	sync.rw_mutex_lock(&workspace_index.mutex)
	defer sync.rw_mutex_unlock(&workspace_index.mutex)
	if workspace_index.files == nil {
		workspace_index.files = make(map[string]Workspace_Index_File, 0, alloc)
		workspace_index.files_by_pkg = make(map[string]map[string]struct{}, 0, alloc)
		workspace_index.importers_by_pkg = make(map[string]map[string]struct{}, 0, alloc)
	}
	workspace_index_upsert_locked(norm_path, entry)
}

workspace_index_update_file_from_disk :: proc(fullpath: string, config: ^common.Config) {
	if fullpath == "" || !strings.has_suffix(fullpath, ".odin") {
		return
	}
	norm_path := workspace_index_normalize_path(fullpath, context.temp_allocator)
	if config != nil && workspace_index_should_skip_file(norm_path, config.profile.exclude_path[:]) {
		workspace_index_remove_file(norm_path)
		return
	}

	alloc := runtime.default_allocator()
	fi, stat_err := os.stat(fullpath, context.temp_allocator)
	if stat_err != nil || fi.type == .Directory {
		workspace_index_remove_file(norm_path)
		return
	}
	data, read_err := os.read_entire_file(fullpath, alloc)
	if read_err != nil {
		workspace_index_remove_file(norm_path)
		return
	}
	defer delete(data, alloc)

	parse_arena: virtual.Arena
	if virtual.arena_init_growing(&parse_arena) != nil {
		return
	}
	defer virtual.arena_destroy(&parse_arena)

	entry: Workspace_Index_File
	if config != nil {
		entry = build_index_entry_from_source(
			norm_path,
			string(data),
			time.to_unix_nanoseconds(fi.modification_time),
			fi.size,
			config.collections,
			config.profile.defines,
			config.profile.os,
			config.profile.arch,
			&parse_arena,
		)
	} else {
		entry = build_index_entry_from_source(
			norm_path,
			string(data),
			time.to_unix_nanoseconds(fi.modification_time),
			fi.size,
			nil,
			nil,
			"",
			"",
			&parse_arena,
		)
	}

	sync.rw_mutex_lock(&workspace_index.mutex)
	defer sync.rw_mutex_unlock(&workspace_index.mutex)
	if workspace_index.files == nil {
		workspace_index.files = make(map[string]Workspace_Index_File, 0, alloc)
		workspace_index.files_by_pkg = make(map[string]map[string]struct{}, 0, alloc)
		workspace_index.importers_by_pkg = make(map[string]map[string]struct{}, 0, alloc)
	}
	workspace_index_upsert_locked(norm_path, entry)
}

workspace_index_remove_file :: proc(fullpath: string) {
	if fullpath == "" {
		return
	}
	norm_path := workspace_index_normalize_path(fullpath, context.temp_allocator)
	alloc := runtime.default_allocator()

	sync.rw_mutex_lock(&workspace_index.mutex)
	defer sync.rw_mutex_unlock(&workspace_index.mutex)
	if old, exists := workspace_index.files[norm_path]; exists {
		workspace_index_remove_from_reverse_maps_locked(norm_path, old)
		for k in workspace_index.files {
			if k == norm_path {
				workspace_index_file_destroy(old)
				delete_key(&workspace_index.files, k)
				delete(k, alloc)
				break
			}
		}
	}
}

workspace_index_collect_reference_candidates :: proc(normalized_pkg: string, paths: ^map[string]struct{}) {
	sync.rw_mutex_shared_lock(&workspace_index.mutex)
	defer sync.rw_mutex_shared_unlock(&workspace_index.mutex)

	if pkg_files, ok := workspace_index.files_by_pkg[normalized_pkg]; ok {
		for file_path in pkg_files {
			add_reference_candidate_path(paths, file_path)
		}
	}
	if importers, ok := workspace_index.importers_by_pkg[normalized_pkg]; ok {
		for file_path in importers {
			add_reference_candidate_path(paths, file_path)
		}
	}
}

workspace_index_search_symbols :: proc(query: string, limit: int) -> ([]WorkspaceSymbol, bool) {
	fields := strings.fields(query, context.temp_allocator)
	matchers := make([dynamic]^common.FuzzyMatcher, 0, len(fields), context.temp_allocator)
	for field in fields {
		append(&matchers, common.make_fuzzy_matcher(field))
	}

	Scored_Symbol :: struct {
		symbol: WorkspaceSymbol,
		score:  f32,
	}

	results := make([dynamic]Scored_Symbol, 0, min(limit, 64), context.temp_allocator)

	sync.rw_mutex_shared_lock(&workspace_index.mutex)
	for file_path, entry in workspace_index.files {
		if request_is_cancelled() {
			sync.rw_mutex_shared_unlock(&workspace_index.mutex)
			return {}, false
		}
		if entry.ignored {
			continue
		}
		file_uri := ""
		for sym in entry.symbols {
			if score, ok := score_name(matchers[:], sym.name); ok {
				if file_uri == "" {
					file_uri = common.create_uri(file_path, context.temp_allocator).uri
				}
				append(&results, Scored_Symbol{
					symbol = WorkspaceSymbol{
						name     = strings.clone(sym.name, context.temp_allocator),
						kind     = sym.kind,
						location = {uri = file_uri, range = sym.range},
					},
					score = score,
				})
			}
		}
	}
	sync.rw_mutex_shared_unlock(&workspace_index.mutex)

	slice.sort_by(results[:], proc(a, b: Scored_Symbol) -> bool {
		if a.score != b.score {
			return b.score < a.score
		}
		return a.symbol.name < b.symbol.name
	})

	count := min(limit, len(results))
	out := make([]WorkspaceSymbol, count, context.temp_allocator)
	for i in 0 ..< count {
		out[i] = results[i].symbol
	}
	return out, true
}
