package tests

import "core:encoding/json"
import path "core:path/slashpath"
import "core:testing"

import "src:common"
import "src:server"

checker_test_root :: proc() -> string {
	when ODIN_OS == .Windows do return "C:/repo"
	return "/repo"
}

@(test)
checker_routes_select_longest_path_prefix :: proc(t: ^testing.T) {
	root := checker_test_root()
	config := common.Config{}
	config.checker_profiles = make([dynamic]common.ConfigProfile)
	defer {
		for &p in config.checker_profiles {
			for s in p.checker_match_paths do delete(s)
			delete(p.checker_match_paths)
			for s in p.checker_path do delete(s)
			delete(p.checker_path)
		}
		delete(config.checker_profiles)
	}

	general := common.ConfigProfile{name = "general"}
	general.checker_match_paths = make([dynamic]string)
	append(&general.checker_match_paths, path.join({root, "game"}))
	general.checker_path = make([dynamic]string)
	append(&general.checker_path, path.join({root, "entry", "general.odin"}))
	append(&config.checker_profiles, general)

	specific := common.ConfigProfile{name = "specific"}
	specific.checker_match_paths = make([dynamic]string)
	append(&specific.checker_match_paths, path.join({root, "game", "ui", "**"}))
	specific.checker_path = make([dynamic]string)
	append(&specific.checker_path, path.join({root, "entry", "ui.odin"}))
	append(&config.checker_profiles, specific)

	saved := path.join({root, "game", "ui", "main.odin"}, context.temp_allocator)
	targets := server.resolve_check_targets(.Saved, {saved, saved}, &config)
	if !testing.expect(t, len(targets) == 1) do return
	testing.expect_value(t, targets[0].profile_index, 1)
	testing.expect_value(t, targets[0].path, path.join({root, "entry", "ui.odin"}, context.temp_allocator))

	boundary := path.join({root, "gameplay", "main.odin"}, context.temp_allocator)
	targets = server.resolve_check_targets(.Saved, {boundary}, &config)
	if !testing.expect(t, len(targets) == 1) do return
	testing.expect_value(t, targets[0].profile_index, -1)
	testing.expect_value(t, targets[0].path, path.join({root, "gameplay"}, context.temp_allocator))
}

@(test)
checker_routes_keep_per_profile_defines :: proc(t: ^testing.T) {
	root := checker_test_root()
	config := common.Config{}
	config.profile = common.ConfigProfile{name = "default", defines = make(map[string]string)}
	config.profile.defines["MODE"] = "default"
	config.checker_profiles = make([dynamic]common.ConfigProfile)
	defer {
		delete(config.profile.defines)
		for &p in config.checker_profiles {
			delete(p.defines)
			for s in p.checker_match_paths do delete(s)
			delete(p.checker_match_paths)
		}
		delete(config.checker_profiles)
	}

	matched := common.ConfigProfile{name = "matched", defines = make(map[string]string)}
	matched.defines["MODE"] = "matched"
	matched.checker_match_paths = make([dynamic]string)
	append(&matched.checker_match_paths, path.join({root, "rt"}))
	append(&config.checker_profiles, matched)

	saved := path.join({root, "rt", "math", "main.odin"}, context.temp_allocator)
	targets := server.resolve_check_targets(.Saved, {saved}, &config)
	if !testing.expect(t, len(targets) == 1) do return
	testing.expect_value(t, targets[0].path, path.join({root, "rt", "math"}, context.temp_allocator))
	profile := server.checker_profile_for_target(&config, targets[0].profile_index)
	testing.expect_value(t, profile.defines["MODE"], "matched")

	other := path.join({root, "misc", "main.odin"}, context.temp_allocator)
	targets = server.resolve_check_targets(.Saved, {other}, &config)
	if !testing.expect(t, len(targets) == 1) do return
	profile = server.checker_profile_for_target(&config, targets[0].profile_index)
	testing.expect_value(t, profile.defines["MODE"], "default")
}

@(test)
checker_routes_resolve_relative_configuration_paths :: proc(t: ^testing.T) {
	root := checker_test_root()
	config := common.Config{}
	options: server.OlsConfig
	data := `{"profile":"ui","profiles":[{"name":"ui","checker_match_paths":["game/ui"],"checker_path":["entry/ui.odin"],"defines":{"MODE":"ui"}}]}`
	if !testing.expect(t, json.unmarshal(transmute([]u8)data, &options, allocator = context.temp_allocator) == nil) do return
	uri := common.create_uri(root, context.temp_allocator)
	server.read_ols_initialize_options(&config, options, uri)
	defer {
		server.destroy_config_profile(&config.profile)
		for &p in config.checker_profiles {
			server.destroy_config_profile(&p)
		}
		delete(config.checker_profiles)
	}

	testing.expect_value(t, config.checker_profiles[0].checker_match_paths[0], path.join({root, "game", "ui"}, context.temp_allocator))
	testing.expect_value(t, config.checker_profiles[0].defines["MODE"], "ui")
	saved := path.join({root, "game", "ui", "main.odin"}, context.temp_allocator)
	targets := server.resolve_check_targets(.Saved, {saved}, &config)
	if !testing.expect(t, len(targets) == 1) do return
	testing.expect_value(t, targets[0].path, path.join({root, "entry", "ui.odin"}, context.temp_allocator))
}

@(test)
checker_routes_preserve_explicit_workspace_check_path :: proc(t: ^testing.T) {
	root := checker_test_root()
	config := common.Config{enable_checker_only_saved = true}
	config.profile.checker_path = make([dynamic]string)
	defer {
		for s in config.profile.checker_path do delete(s)
		delete(config.profile.checker_path)
	}
	append(&config.profile.checker_path, path.join({root, "entry", "main.odin"}))

	targets := server.resolve_check_targets(.Workspace, {}, &config)
	if !testing.expect(t, len(targets) == 1) do return
	testing.expect_value(t, targets[0].path, path.join({root, "entry", "main.odin"}, context.temp_allocator))
	testing.expect_value(t, targets[0].profile_index, -1)
}

@(test)
checker_jobs_keep_profile_defines_separate :: proc(t: ^testing.T) {
	targets := []server.Check_Target{
		{"/repo/game", 0},
		{"/repo/game/ui", 0},
		{"/repo/tools", 1},
		{"/repo/entry/main.odin", 1},
		{"/repo/misc", -1},
	}
	jobs := server.resolve_check_jobs(targets, true)
	if !testing.expect(t, len(jobs) == 4) do return
	testing.expect_value(t, len(jobs[0].paths), 2)
	testing.expect_value(t, jobs[0].profile_index, 0)
	for job in jobs {
		for check_path in job.paths {
			found := false
			for target in targets {
				if target.path == check_path {
					testing.expect_value(t, job.profile_index, target.profile_index)
					found = true
				}
			}
			testing.expect(t, found)
		}
	}
	jobs = server.resolve_check_jobs(targets, false)
	testing.expect_value(t, len(jobs), len(targets))
}

@(test)
checker_routes_changed_documents_like_saved_documents :: proc(t: ^testing.T) {
	root := checker_test_root()
	config := common.Config{}
	file := path.join({root, "game", "main.odin"}, context.temp_allocator)
	targets := server.resolve_check_targets(.Changed, {file}, &config)
	if !testing.expect(t, len(targets) == 1) do return
	testing.expect_value(t, targets[0].path, path.join({root, "game"}, context.temp_allocator))
}
