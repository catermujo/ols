#+feature dynamic-literals
package server

import "base:runtime"
import "core:fmt"
import "core:hash"
import "core:mem/virtual"
import "core:odin/ast"
import "core:odin/parser"
import "core:odin/tokenizer"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sync"

import "src:common"

When_Expr_Unknown :: struct {}

When_Expr :: union {
	int, //Integers types
	bool, //Boolean types
	string, //Enum types - those are the hardcoded options from i.e. ODIN_OS
	^ast.Expr,
	When_Expr_Unknown,
}

@(private = "file")
When_Const_Cache_Entry :: struct {
	consts: map[string]When_Expr,
}

@(private = "file")
Deferred_When_Const :: struct {
	name:     string,
	expr_src: string,
	resolved: bool,
}

@(private = "file")
when_const_cache_mutex: sync.Mutex

@(private = "file")
when_const_cache: map[string]When_Const_Cache_Entry

@(private = "file")
when_const_cache_defines_hash: u64

@(private = "file")
when_const_cache_has_hash: bool

@(private = "file")
when_normalize_dir :: proc(dir: string, allocator := context.temp_allocator) -> string {
	cleaned, err := filepath.clean(dir, allocator)
	if err != nil {
		cleaned = dir
	}
	forward, _ := filepath.replace_separators(cleaned, '/', allocator)
	when ODIN_OS == .Windows {
		return strings.to_lower(forward, allocator)
	}
	return forward
}

@(private = "file")
destroy_when_const_cache_entry :: proc(entry: When_Const_Cache_Entry) {
	alloc := runtime.default_allocator()
	for k, v in entry.consts {
		if s, is_str := v.(string); is_str {
			delete(s, alloc)
		}
		delete(k, alloc)
	}
	delete(entry.consts)
}

@(private = "file")
when_const_cache_clear_locked :: proc() {
	alloc := runtime.default_allocator()
	for dir, entry in when_const_cache {
		destroy_when_const_cache_entry(entry)
		delete(dir, alloc)
	}
	delete(when_const_cache)
	when_const_cache = {}
	when_const_cache_has_hash = false
	when_const_cache_defines_hash = 0
}

when_const_cache_clear :: proc() {
	sync.mutex_lock(&when_const_cache_mutex)
	defer sync.mutex_unlock(&when_const_cache_mutex)
	when_const_cache_clear_locked()
}

when_const_cache_invalidate_dir :: proc(dir: string) {
	if dir == "" do return
	norm := when_normalize_dir(dir, context.temp_allocator)
	alloc := runtime.default_allocator()

	sync.mutex_lock(&when_const_cache_mutex)
	defer sync.mutex_unlock(&when_const_cache_mutex)
	if entry, ok := when_const_cache[norm]; ok {
		for k in when_const_cache {
			if k == norm {
				destroy_when_const_cache_entry(entry)
				delete_key(&when_const_cache, k)
				delete(k, alloc)
				break
			}
		}
	}
}

@(private = "file")
compute_when_defines_hash :: proc(defines: map[string]string, profile_os, profile_arch: string) -> u64 {
	h := u64(0xcbf29ce484222325)
	h = hash.fnv64a(transmute([]byte)profile_os, h)
	h = hash.fnv64a([]byte{0}, h)
	h = hash.fnv64a(transmute([]byte)profile_arch, h)
	h = hash.fnv64a([]byte{0}, h)

	keys := make([dynamic]string, 0, len(defines), context.temp_allocator)
	for k in defines {
		append(&keys, k)
	}
	slice.sort(keys[:])
	for k in keys {
		h = hash.fnv64a(transmute([]byte)k, h)
		h = hash.fnv64a([]byte{'='}, h)
		h = hash.fnv64a(transmute([]byte)defines[k], h)
		h = hash.fnv64a([]byte{'\n'}, h)
	}
	return h
}

//Because we use configuration with os names that match the files instead of the enum, i.e. my_file_windows.odin, we have to convert back and fourth.
@(private = "file")
convert_os_string: map[string]string = {
	"windows"      = "Windows",
	"darwin"       = "Darwin",
	"linux"        = "Linux",
	"freebsd"      = "FreeBSD",
	"wasi"         = "WASI",
	"js"           = "JS",
	"freestanding" = "Freestanding",
	"openbsd"      = "OpenBSD",
	"netbsd"       = "NetBSD",
	"orca"         = "Orca",
	"uefi"         = "UEFI",
}

// Profile defines seed for when-condition evaluation.
make_when_expr_map :: proc(defines := common.config.profile.defines) -> map[string]When_Expr {
	return make_when_expr_map_with_profile(defines, common.config.profile.os, common.config.profile.arch)
}

make_when_expr_map_with_profile :: proc(
	defines: map[string]string,
	profile_os: string,
	profile_arch: string,
) -> map[string]When_Expr {
	when_expr_map := make(map[string]When_Expr, context.temp_allocator)

	for key, value in defines {
		resolved := resolve_when_ident(when_expr_map, value, false, profile_os, profile_arch) or_continue
		if _, unknown := resolved.(When_Expr_Unknown); unknown {
			resolved = value
		}
		if b, is_bool := resolved.(bool); is_bool && !b {
			if _, is_bool_text := strconv.parse_bool(value); !is_bool_text {
				resolved = value
			}
		}
		when_expr_map[key] = resolved
	}

	return when_expr_map
}

/*
Limited static fold of a package-level constant into the when map.
Only immutable consts whose RHS resolves to bool/int/string under the
existing when evaluator are registered (defines, literals, !, &&, ||,
parens, string compares). Unknown idents still default to false bool.
Profile defines win over package names.
*/
register_when_const :: proc(
	when_expr_map: ^map[string]When_Expr,
	name: string,
	value: ^ast.Expr,
	defer_unknown := false,
) {
	if name == "" || value == nil {
		return
	}
	if name in when_expr_map^ {
		return
	}

	resolved, ok := resolve_when_expr(when_expr_map^, value, defer_unknown)
	if !ok {
		return
	}

	// Only scalars are useful as when-condition bindings.
	#partial switch v in resolved {
	case bool:
		when_expr_map^[strings.clone(name, context.temp_allocator)] = v
	case int:
		when_expr_map^[strings.clone(name, context.temp_allocator)] = v
	case string:
		when_expr_map^[strings.clone(name, context.temp_allocator)] = strings.clone(v, context.temp_allocator)
	}
}

// Register foldable consts from a value declaration (immutable only).
register_when_consts_from_value_decl :: proc(
	when_expr_map: ^map[string]When_Expr,
	file: ast.File,
	value_decl: ^ast.Value_Decl,
	defer_unknown := false,
) {
	if value_decl == nil || value_decl.is_mutable {
		return
	}

	for name, i in value_decl.names {
		if len(value_decl.values) <= i {
			continue
		}
		name_str := get_ast_node_string(name, file.src)
		register_when_const(when_expr_map, name_str, value_decl.values[i], defer_unknown)
	}
}

// Multi-pass fold of package globals (map order is unstable).
register_when_consts_from_globals :: proc(when_expr_map: ^map[string]When_Expr, globals: map[string]GlobalExpr) {
	// Enough passes for short const chains (A :: B, B :: !C).
	for _ in 0 ..< 8 {
		added := false
		for name, global in globals {
			if .Mutable in global.flags {
				continue
			}
			if global.value_expr == nil {
				continue
			}
			if name in when_expr_map^ {
				continue
			}
			before := len(when_expr_map)
			register_when_const(when_expr_map, name, global.value_expr)
			if len(when_expr_map) > before {
				added = true
			}
		}
		if !added {
			break
		}
	}
}

register_when_consts_from_file :: proc(when_expr_map: ^map[string]When_Expr, file: ast.File) {
	for _ in 0 ..< 8 {
		before := len(when_expr_map)
		for decl in file.decls {
			if value_decl, ok := decl.derived.(^ast.Value_Decl); ok {
				register_when_consts_from_value_decl(when_expr_map, file, value_decl, defer_unknown = true)
			}
		}
		if len(when_expr_map) == before do break
	}
}

append_when_tag_identifiers :: proc(names: ^[dynamic]string, tag: string) {
	text := strings.trim_space(tag)
	if !strings.has_prefix(text, "#+when") do return
	if len(text) > len("#+when") && !strings.is_space(rune(text[len("#+when")])) do return

	tok: tokenizer.Tokenizer
	tokenizer.init(&tok, strings.trim_space(text[len("#+when"):]), "<when tag>", nil)
	for {
		ident := tokenizer.scan(&tok)
		if ident.kind == .EOF do break
		if ident.kind != .Ident || ident.text == "true" || ident.text == "false" do continue
		found := false
		for name in names^ {
			if name == ident.text {
				found = true
				break
			}
		}
		if !found do append(names, ident.text)
	}
}

when_tag_identifiers_resolved :: proc(when_expr_map: map[string]When_Expr, names: []string) -> bool {
	if len(names) == 0 do return false
	for name in names {
		if name != "ODIN_OS" && name != "ODIN_ARCH" && name not_in when_expr_map do return false
	}
	return true
}

source_may_declare_ident :: proc(source: string, names: []string) -> bool {
	for name in names {
		if name == "" do continue
		remaining := source
		for {
			index := strings.index(remaining, name)
			if index < 0 do break
			end := index + len(name)
			for end < len(remaining) && strings.is_space(rune(remaining[end])) do end += 1
			if end < len(remaining) && remaining[end] == ':' do return true
			remaining = remaining[index + len(name):]
		}
	}
	return false
}

@(private = "file")
is_potentially_foldable_when_expr :: proc(expr: ^ast.Expr) -> bool {
	if expr == nil do return false
	#partial switch e in expr.derived {
	case ^ast.Ident, ^ast.Basic_Lit, ^ast.Implicit_Selector_Expr:
		return true
	case ^ast.Paren_Expr:
		return is_potentially_foldable_when_expr(e.expr)
	case ^ast.Unary_Expr:
		return e.op.kind == .Not && is_potentially_foldable_when_expr(e.expr)
	case ^ast.Binary_Expr:
		#partial switch e.op.kind {
		case .Cmp_Eq, .Not_Eq, .Lt, .Gt, .Lt_Eq, .Gt_Eq, .Cmp_And, .Cmp_Or:
			return is_potentially_foldable_when_expr(e.left) && is_potentially_foldable_when_expr(e.right)
		}
		return false
	case ^ast.Call_Expr:
		if directive, ok := e.expr.derived.(^ast.Basic_Directive); ok &&
		   directive.name == "config" && len(e.args) == 2 {
			_, is_ident := e.args[0].derived.(^ast.Ident)
			return is_ident && is_potentially_foldable_when_expr(e.args[1])
		}
		return false
	}
	return false
}

@(private = "file")
store_scalar_when_const :: proc(dst: ^map[string]When_Expr, name: string, value: When_Expr) {
	alloc := runtime.default_allocator()
	#partial switch v in value {
	case bool:
		dst^[strings.clone(name, alloc)] = v
	case int:
		dst^[strings.clone(name, alloc)] = v
	case string:
		dst^[strings.clone(name, alloc)] = strings.clone(v, alloc)
	}
}

@(private = "file")
scan_dir_when_consts :: proc(
	dir: string,
	defines: map[string]string,
	profile_os: string,
	profile_arch: string,
) -> map[string]When_Expr {
	alloc := runtime.default_allocator()
	result := make(map[string]When_Expr, 0, alloc)

	scratch: virtual.Arena
	if virtual.arena_init_growing(&scratch) != nil do return result
	defer virtual.arena_destroy(&scratch)
	scratch_alloc := virtual.arena_allocator(&scratch)

	parse_arena: virtual.Arena
	if virtual.arena_init_growing(&parse_arena) != nil do return result
	defer virtual.arena_destroy(&parse_arena)
	parse_alloc := virtual.arena_allocator(&parse_arena)

	prev_alloc := context.allocator
	prev_temp := context.temp_allocator
	defer {
		context.allocator = prev_alloc
		context.temp_allocator = prev_temp
	}
	context.allocator = scratch_alloc
	context.temp_allocator = scratch_alloc

	eval_map := make_when_expr_map_with_profile(defines, profile_os, profile_arch)
	deferred := make([dynamic]Deferred_When_Const, scratch_alloc)

	paths, err := filepath.glob(fmt.tprintf("%s/*.odin", dir), scratch_alloc)
	if err != nil do return result

	for p in paths {
		virtual.arena_free_all(&parse_arena)
		data, read_err := os.read_entire_file(p, parse_alloc)
		if read_err != nil do continue
		src := string(data)
		if common.has_ignore_file_tag(src) || !strings.contains(src, "::") {
			continue
		}

		sibling := ast.File{fullpath = p, src = src}
		parsed := false
		{
			context.allocator = parse_alloc
			context.temp_allocator = parse_alloc
			par := parser.Parser{flags = {.Optional_Semicolons}}
			parsed = parser.parse_file(&par, &sibling)
		}
		if !parsed || sibling.syntax_error_count > 0 {
			continue
		}

		for decl in sibling.decls {
			value_decl, ok := decl.derived.(^ast.Value_Decl)
			if !ok || value_decl.is_mutable do continue
			for name_node, i in value_decl.names {
				if len(value_decl.values) <= i do continue
				rhs := value_decl.values[i]
				if !is_potentially_foldable_when_expr(rhs) do continue
				name_str := get_ast_node_string(name_node, src)
				if name_str == "" || name_str in eval_map do continue

				resolved, res_ok := resolve_when_expr(eval_map, rhs, defer_unknown = true, profile_os = profile_os, profile_arch = profile_arch)
				if res_ok {
					#partial switch v in resolved {
					case bool:
						cloned_name := strings.clone(name_str, scratch_alloc)
						eval_map[cloned_name] = v
						store_scalar_when_const(&result, name_str, v)
					case int:
						cloned_name := strings.clone(name_str, scratch_alloc)
						eval_map[cloned_name] = v
						store_scalar_when_const(&result, name_str, v)
					case string:
						cloned_name := strings.clone(name_str, scratch_alloc)
						eval_map[cloned_name] = strings.clone(v, scratch_alloc)
						store_scalar_when_const(&result, name_str, v)
					}
				} else if rhs.pos.offset >= 0 && rhs.end.offset >= rhs.pos.offset && int(rhs.end.offset) <= len(src) {
					append(&deferred, Deferred_When_Const{
						name     = strings.clone(name_str, scratch_alloc),
						expr_src = strings.clone(src[rhs.pos.offset:rhs.end.offset], scratch_alloc),
					})
				}
			}
		}
	}

	for _ in 0 ..< 8 {
		added := false
		for &item in deferred {
			if item.resolved || item.name in eval_map {
				item.resolved = true
				continue
			}
			virtual.arena_free_all(&parse_arena)
			snippet := fmt.aprintf("package c\n%s :: %s\n", item.name, item.expr_src, allocator = parse_alloc)
			snippet_file := ast.File{fullpath = "<when const>", src = snippet}
			parsed := false
			{
				context.allocator = parse_alloc
				context.temp_allocator = parse_alloc
				par := parser.Parser{flags = {.Optional_Semicolons}}
				parsed = parser.parse_file(&par, &snippet_file)
			}
			if !parsed || snippet_file.syntax_error_count > 0 || len(snippet_file.decls) != 1 {
				item.resolved = true
				continue
			}
			decl, ok := snippet_file.decls[0].derived.(^ast.Value_Decl)
			if !ok || len(decl.values) != 1 {
				item.resolved = true
				continue
			}
			resolved, res_ok := resolve_when_expr(eval_map, decl.values[0], defer_unknown = true, profile_os = profile_os, profile_arch = profile_arch)
			if res_ok {
				#partial switch v in resolved {
				case bool:
					eval_map[item.name] = v
					store_scalar_when_const(&result, item.name, v)
					item.resolved = true
					added = true
				case int:
					eval_map[item.name] = v
					store_scalar_when_const(&result, item.name, v)
					item.resolved = true
					added = true
				case string:
					eval_map[item.name] = strings.clone(v, scratch_alloc)
					store_scalar_when_const(&result, item.name, v)
					item.resolved = true
					added = true
				}
			}
		}
		if !added do break
	}

	return result
}

@(private = "file")
register_when_consts_from_package_with_profile :: proc(
	when_expr_map: ^map[string]When_Expr,
	file: ast.File,
	needed: []string,
	defines: map[string]string,
	profile_os: string,
	profile_arch: string,
) {
	if when_tag_identifiers_resolved(when_expr_map^, needed) do return

	dir := filepath.dir(file.fullpath)
	if dir == "" do return
	norm_dir := when_normalize_dir(dir, context.temp_allocator)
	def_hash := compute_when_defines_hash(defines, profile_os, profile_arch)

	sync.mutex_lock(&when_const_cache_mutex)
	if when_const_cache_has_hash && when_const_cache_defines_hash != def_hash {
		when_const_cache_clear_locked()
	}
	if entry, ok := when_const_cache[norm_dir]; ok {
		for k, v in entry.consts {
			if k not_in when_expr_map^ {
				#partial switch sv in v {
				case bool:
					when_expr_map^[strings.clone(k, context.temp_allocator)] = sv
				case int:
					when_expr_map^[strings.clone(k, context.temp_allocator)] = sv
				case string:
					when_expr_map^[strings.clone(k, context.temp_allocator)] = strings.clone(sv, context.temp_allocator)
				}
			}
		}
		sync.mutex_unlock(&when_const_cache_mutex)
		return
	}
	sync.mutex_unlock(&when_const_cache_mutex)

	scanned := scan_dir_when_consts(dir, defines, profile_os, profile_arch)

	alloc := runtime.default_allocator()
	sync.mutex_lock(&when_const_cache_mutex)
	if when_const_cache_has_hash && when_const_cache_defines_hash != def_hash {
		when_const_cache_clear_locked()
	}
	if when_const_cache.allocator.procedure == nil {
		when_const_cache = make(map[string]When_Const_Cache_Entry, 0, alloc)
	}
	when_const_cache_defines_hash = def_hash
	when_const_cache_has_hash = true
	if old_entry, exists := when_const_cache[norm_dir]; exists {
		destroy_when_const_cache_entry(old_entry)
		when_const_cache[norm_dir] = When_Const_Cache_Entry{consts = scanned}
	} else {
		when_const_cache[strings.clone(norm_dir, alloc)] = When_Const_Cache_Entry{consts = scanned}
	}
	for k, v in scanned {
		if k not_in when_expr_map^ {
			#partial switch sv in v {
			case bool:
				when_expr_map^[strings.clone(k, context.temp_allocator)] = sv
			case int:
				when_expr_map^[strings.clone(k, context.temp_allocator)] = sv
			case string:
				when_expr_map^[strings.clone(k, context.temp_allocator)] = strings.clone(sv, context.temp_allocator)
			}
		}
	}
	sync.mutex_unlock(&when_const_cache_mutex)
}

register_when_consts_from_package :: proc(
	when_expr_map: ^map[string]When_Expr,
	file: ast.File,
	needed: []string = nil,
) {
	register_when_consts_from_package_with_profile(
		when_expr_map,
		file,
		needed,
		common.config.profile.defines,
		common.config.profile.os,
		common.config.profile.arch,
	)
}

// The tooling parser does not expose #+when as a File_Tags field. Parse its
// expression as an Odin constant expression, then use the same scalar map as
// ordinary when statements.
resolve_file_when_tag :: proc(
	tag: string,
	when_expr_map: map[string]When_Expr,
	profile_os := "",
	profile_arch := "",
) -> (bool, bool) {
	allocator := context.allocator
	context.allocator = context.temp_allocator
	defer context.allocator = allocator
	text := strings.trim_space(tag)
	if !strings.has_prefix(text, "#+when") do return false, false
	if len(text) > len("#+when") && !strings.is_space(rune(text[len("#+when")])) do return false, false
	expr_text := strings.trim_space(text[len("#+when"):])
	if expr_text == "" do return false, false

	source := fmt.tprintf("package when_tag\nTAG :: %s\n", expr_text)
	file := ast.File {src = source, fullpath = "<when tag>"}
	p := parser.Parser {flags = {.Optional_Semicolons}}
	if !parser.parse_file(&p, &file) || file.syntax_error_count > 0 || len(file.decls) != 1 {
		return false, false
	}
	decl, ok := file.decls[0].derived.(^ast.Value_Decl)
	if !ok || len(decl.values) != 1 do return false, false
	value, resolved := resolve_when_expr(when_expr_map, decl.values[0], false, profile_os, profile_arch)
	if !resolved do return false, false
	if _, unknown := value.(When_Expr_Unknown); unknown do return false, false
	if condition, ok := value.(bool); ok do return condition, true
	return false, false
}

has_file_when_tag :: proc(file: ast.File) -> bool {
	for tag in file.tags {
		text := strings.trim_space(tag.text)
		if strings.has_prefix(text, "#+when") &&
		   (len(text) == len("#+when") || strings.is_space(rune(text[len("#+when")]))) {
			return true
		}
	}
	return false
}

// Resolve header tags before parsing the body. An unresolved name may be a
// constant declared in this file, so leave that file for the normal pass.
file_when_tags_exclude_with_profile :: proc(
	source, fullpath: string,
	defines: map[string]string,
	profile_os: string,
	profile_arch: string,
) -> bool {
	scratch: virtual.Arena
	if virtual.arena_init_growing(&scratch) != nil do return false
	defer virtual.arena_destroy(&scratch)
	prev_temp := context.temp_allocator
	context.temp_allocator = virtual.arena_allocator(&scratch)
	defer context.temp_allocator = prev_temp

	tok: tokenizer.Tokenizer
	tokenizer.init(&tok, source, fullpath, nil)
	tags := make([dynamic]string, context.temp_allocator)
	header: for {
		token := tokenizer.scan(&tok)
		#partial switch token.kind {
		case .Package, .EOF:
			break header
		case .File_Tag:
			text := strings.trim_space(token.text)
			if strings.has_prefix(text, "#+when") &&
			   (len(text) == len("#+when") || strings.is_space(rune(text[len("#+when")]))) {
				append(&tags, text)
			}
		}
	}
	if len(tags) == 0 do return false

	when_expr_map := make_when_expr_map_with_profile(defines, profile_os, profile_arch)
	needed := make([dynamic]string, context.temp_allocator)
	for tag in tags do append_when_tag_identifiers(&needed, tag)
	register_when_consts_from_package_with_profile(
		&when_expr_map,
		ast.File{fullpath = fullpath},
		needed[:],
		defines,
		profile_os,
		profile_arch,
	)
	for tag in tags {
		expr_text := strings.trim_space(tag[len("#+when"):])
		ident_tok: tokenizer.Tokenizer
		tokenizer.init(&ident_tok, expr_text, fullpath, nil)
		known := true
		for {
			ident := tokenizer.scan(&ident_tok)
			if ident.kind == .EOF do break
			if ident.kind == .Ident && ident.text != "true" && ident.text != "false" {
				if _, ok := when_expr_map[ident.text]; !ok && ident.text != "ODIN_OS" && ident.text != "ODIN_ARCH" {
					known = false
					break
				}
			}
		}
		if known {
			condition, resolved := resolve_file_when_tag(tag, when_expr_map, profile_os, profile_arch)
			if resolved && !condition do return true
		}
	}
	return false
}

file_when_tags_exclude :: proc(source, fullpath: string) -> bool {
	return file_when_tags_exclude_with_profile(
		source,
		fullpath,
		common.config.profile.defines,
		common.config.profile.os,
		common.config.profile.arch,
	)
}

resolve_when_ident :: proc(
	when_expr_map: map[string]When_Expr,
	ident: string,
	defer_unknown := false,
	profile_os := "",
	profile_arch := "",
) -> (When_Expr, bool) {
	switch ident {
	case "ODIN_OS":
		effective_os := profile_os != "" ? profile_os : common.config.profile.os
		if effective_os != "" {
			os, ok := convert_os_string[effective_os]
			if ok {
				return os, true
			} else {
				return fmt.tprint(ODIN_OS), true
			}
		} else {
			return fmt.tprint(ODIN_OS), true
		}
	case "ODIN_ARCH":
		effective_arch := profile_arch != "" ? profile_arch : common.config.profile.arch
		if effective_arch != "" {
			return effective_arch, true
		} else {
			return fmt.tprint(ODIN_ARCH), true
		}
	}

	if ident in when_expr_map {
		value := when_expr_map[ident]
		// Fully resolve stored AST fragments (if any) so conditions see scalars.
		#partial switch v in value {
		case ^ast.Expr:
			return resolve_when_expr(when_expr_map, v, defer_unknown, profile_os, profile_arch)
		}
		return value, true
	}

	if v, ok := strconv.parse_int(ident); ok {
		return v, true
	} else if v, ok := strconv.parse_bool(ident); ok {
		return v, true
	}
	if len(ident) >= 2 && (ident[0] == '"' || ident[0] == '`') {
		if value, _, err := strconv.unquote_string(ident, context.temp_allocator); err == nil {
			return value, true
		}
	}

	if defer_unknown && !strings.has_prefix(ident, "ODIN_") do return {}, false
	return When_Expr_Unknown{}, true
}

resolve_when_expr :: proc(
	when_expr_map: map[string]When_Expr,
	when_expr: When_Expr,
	defer_unknown := false,
	profile_os := "",
	profile_arch := "",
) -> (
	_when_expr: When_Expr,
	ok: bool,
) {

	switch expr in when_expr {
	case int:
		return expr, true
	case bool:
		return expr, true
	case string:
		return expr, true
	case When_Expr_Unknown:
		return expr, true
	case ^ast.Expr:
		#partial switch odin_expr in expr.derived {
		case ^ast.Paren_Expr:
			return resolve_when_expr(when_expr_map, odin_expr.expr, defer_unknown, profile_os, profile_arch)
		case ^ast.Ident:
			return resolve_when_ident(when_expr_map, odin_expr.name, defer_unknown, profile_os, profile_arch)
		case ^ast.Basic_Lit:
			if odin_expr.tok.kind == .String {
				s, _, err := strconv.unquote_string(odin_expr.tok.text, context.temp_allocator)
				return s, err == nil
			}
			return resolve_when_ident(when_expr_map, odin_expr.tok.text, defer_unknown, profile_os, profile_arch)
		case ^ast.Call_Expr:
			if directive, ok := odin_expr.expr.derived.(^ast.Basic_Directive); ok &&
			   directive.name == "config" && len(odin_expr.args) == 2 {
				if name, ok := odin_expr.args[0].derived.(^ast.Ident); ok {
					if value, exists := when_expr_map[name.name]; exists do return value, true
					return resolve_when_expr(when_expr_map, odin_expr.args[1], defer_unknown, profile_os, profile_arch)
				}
			}
		case ^ast.Implicit_Selector_Expr:
			return odin_expr.field.name, true
		case ^ast.Selector_Expr:
			return When_Expr_Unknown{}, true
		case ^ast.Unary_Expr:
			if odin_expr.op.kind == .Not {
				expr := resolve_when_expr(when_expr_map, odin_expr.expr, defer_unknown, profile_os, profile_arch) or_return
				if _, unknown := expr.(When_Expr_Unknown); unknown do return expr, true
				b := expr.(bool) or_return
				return !b, true
			}
		case ^ast.Binary_Expr:
			lhs := resolve_when_expr(when_expr_map, odin_expr.left, defer_unknown, profile_os, profile_arch) or_return
			if lhs_bool, ok := lhs.(bool); ok {
				if odin_expr.op.kind == .Cmp_And && !lhs_bool do return false, true
				if odin_expr.op.kind == .Cmp_Or && lhs_bool do return true, true
			}
			rhs := resolve_when_expr(when_expr_map, odin_expr.right, defer_unknown, profile_os, profile_arch) or_return
			_, lhs_unknown := lhs.(When_Expr_Unknown)
			_, rhs_unknown := rhs.(When_Expr_Unknown)
			if lhs_unknown || rhs_unknown {
				if odin_expr.op.kind == .Cmp_And {
					if value, ok := rhs.(bool); ok && !value do return false, true
				}
				if odin_expr.op.kind == .Cmp_Or {
					if value, ok := rhs.(bool); ok && value do return true, true
				}
				return When_Expr_Unknown{}, true
			}

			lhs_bool, lhs_is_bool := lhs.(bool)
			rhs_bool, rhs_is_bool := rhs.(bool)

			lhs_int, lhs_is_int := lhs.(int)
			rhs_int, rhs_is_int := rhs.(int)

			lhs_string, lhs_is_string := lhs.(string)
			rhs_string, rhs_is_string := rhs.(string)

			if lhs_is_string && rhs_is_string {
				#partial switch odin_expr.op.kind {
				case .Cmp_Eq:
					return lhs_string == rhs_string, true
				case .Not_Eq:
					return lhs_string != rhs_string, true
				case .Lt:
					return lhs_string < rhs_string, true
				case .Gt:
					return lhs_string > rhs_string, true
				case .Lt_Eq:
					return lhs_string <= rhs_string, true
				case .Gt_Eq:
					return lhs_string >= rhs_string, true
				}
			} else if lhs_is_bool && rhs_is_bool {
				#partial switch odin_expr.op.kind {
				case .Cmp_Eq:
					return lhs_bool == rhs_bool, true
				case .Not_Eq:
					return lhs_bool != rhs_bool, true
				case .Cmp_And:
					return lhs_bool && rhs_bool, true
				case .Cmp_Or:
					return lhs_bool || rhs_bool, true
				}
			} else if lhs_is_int && rhs_is_int {
				#partial switch odin_expr.op.kind {
				case .Cmp_Eq:
					return lhs_int == rhs_int, true
				case .Not_Eq:
					return lhs_int != rhs_int, true
				case .Lt:
					return lhs_int < rhs_int, true
				case .Gt:
					return lhs_int > rhs_int, true
				case .Lt_Eq:
					return lhs_int <= rhs_int, true
				case .Gt_Eq:
					return lhs_int >= rhs_int, true
				}
			}

			return {}, false
		}
	}


	return {}, false
}


resolve_when_condition :: proc(condition: ^ast.Expr, when_expr_map: map[string]When_Expr) -> bool {
	if condition == nil {
		return false
	}

	if when_expr, ok := resolve_when_expr(when_expr_map, condition); ok {
		if _, unknown := when_expr.(When_Expr_Unknown); unknown do return true
		b, is_bool := when_expr.(bool)
		return is_bool && b
	}

	return false
}
