package server

import "base:runtime"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:time"

import "src:common"

BuildCache :: struct {
	loaded_pkgs: map[string]PackageCacheInfo,
	pkg_aliases: map[string][dynamic]string,
}

PackageCacheInfo :: struct {
	timestamp: time.Time,
}

@(thread_local)
build_cache: BuildCache

@(private = "file")
pending_pkg_aliases_mutex: sync.Mutex

@(private = "file")
pending_pkg_aliases: map[string][dynamic]string

@(private = "file")
pending_pkg_aliases_ready: bool

@(private = "file")
clear_pending_package_aliases_locked :: proc() {
	alloc := runtime.default_allocator()
	for collection_name, alias_array in pending_pkg_aliases {
		for alias in alias_array {
			delete(alias, alloc)
		}
		delete(alias_array)
		delete(collection_name, alloc)
	}
	delete(pending_pkg_aliases)
	pending_pkg_aliases = {}
	pending_pkg_aliases_ready = false
}

clear_pending_package_aliases :: proc() {
	sync.mutex_lock(&pending_pkg_aliases_mutex)
	defer sync.mutex_unlock(&pending_pkg_aliases_mutex)
	clear_pending_package_aliases_locked()
}

set_pending_package_aliases :: proc(aliases: map[string][dynamic]string) {
	sync.mutex_lock(&pending_pkg_aliases_mutex)
	defer sync.mutex_unlock(&pending_pkg_aliases_mutex)
	clear_pending_package_aliases_locked()
	pending_pkg_aliases = aliases
	pending_pkg_aliases_ready = true
}

flush_pending_package_aliases :: proc() {
	sync.mutex_lock(&pending_pkg_aliases_mutex)
	if !pending_pkg_aliases_ready {
		sync.mutex_unlock(&pending_pkg_aliases_mutex)
		return
	}
	pending := pending_pkg_aliases
	pending_pkg_aliases = {}
	pending_pkg_aliases_ready = false
	sync.mutex_unlock(&pending_pkg_aliases_mutex)

	clear_all_package_aliases()

	alloc := runtime.default_allocator()
	for collection_name, alias_array in pending {
		matched_key := ""
		for config_key in common.config.collections {
			if config_key == collection_name {
				matched_key = config_key
				break
			}
		}
		if matched_key != "" {
			aliases := make([dynamic]string, 0, len(alias_array))
			for alias in alias_array {
				append(&aliases, strings.clone(alias))
			}
			build_cache.pkg_aliases[matched_key] = aliases
		}
		for alias in alias_array {
			delete(alias, alloc)
		}
		delete(alias_array)
		delete(collection_name, alloc)
	}
	delete(pending)
}


clear_all_package_aliases :: proc() {
	for collection_name, alias_array in build_cache.pkg_aliases {
		for alias in alias_array {
			delete(alias)
		}
		delete(alias_array)
	}

	clear(&build_cache.pkg_aliases)
}

//Go through all the collections to find all the possible packages that exists
find_all_package_aliases :: proc(config: ^common.Config) {
	for k, v in config.collections {
		pkgs := make([dynamic]string, context.temp_allocator)
		append_packages(
			v,
			&pkgs,
			{},
			context.temp_allocator,
			skip_hidden = config.enable_auto_import_skip_hidden_paths,
		)

		resolved_collection := ""
		if resolved, err := filepath.abs(v, context.temp_allocator); err == nil {
			resolved_collection = resolved
		}

		for pkg in pkgs {
			if pkg, ok := relative_package_path(v, resolved_collection, pkg); ok {
				forward_pkg, _ := filepath.replace_separators(pkg, '/', context.temp_allocator)
				if k not_in build_cache.pkg_aliases {
					build_cache.pkg_aliases[k] = make([dynamic]string)
				}

				aliases := &build_cache.pkg_aliases[k]

				append(aliases, strings.clone(forward_pkg))
			}
		}
	}
}

relative_package_path :: proc(
	collection_path: string,
	resolved_collection_path: string,
	pkg: string,
	allocator := context.temp_allocator,
) -> (string, bool) {
	if rel, err := filepath.rel(collection_path, pkg, allocator); err == .None {
		if !is_escaping_relative_path(rel) {
			return rel, true
		}
	}

	if resolved_collection_path != "" {
		if rel, err := filepath.rel(resolved_collection_path, pkg, allocator); err == .None {
			if !is_escaping_relative_path(rel) {
				return rel, true
			}
		}
	}

	return "", false
}

is_escaping_relative_path :: proc(rel: string) -> bool {
	if rel == ".." {
		return true
	}

	if strings.has_prefix(rel, "../") {
		return true
	}

	when ODIN_OS == .Windows {
		if strings.has_prefix(rel, "..\\") {
			return true
		}
	}

	return false
}

refresh_package_aliases_if_hidden_paths_changed :: proc(
	previous_value: bool,
	config: ^common.Config,
) -> bool {
	if previous_value == config.enable_auto_import_skip_hidden_paths {
		return false
	}

	clear_all_package_aliases()
	find_all_package_aliases(config)

	return true
}
