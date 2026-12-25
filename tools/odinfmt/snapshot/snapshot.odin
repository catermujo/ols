package odinfmt_testing

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:text/scanner"

import "src:odin/format"
import "src:odin/printer"

format_file :: proc(filepath: string, allocator := context.allocator) -> (string, bool) {
	if data, err := os.read_entire_file(filepath, allocator); err == nil {
		config := read_config_file_or_default(filepath)
		return format.format(filepath, string(data), config, {.Optional_Semicolons}, allocator)
	} else {
		return "", false
	}
}

read_config_file_or_default :: proc(fullpath: string, allocator := context.allocator) -> printer.Config {
	default_style := format.default_style
	default_style.character_width = 80
	default_style.newline_style = .LF //We want to make sure it works on linux and windows.

	dirpath := filepath.dir(fullpath)
	configpath := fmt.tprintf("%v/odinfmt.json", dirpath)

	if (os.exists(configpath)) {
		json_config := default_style
		if data, err := os.read_entire_file(configpath, allocator); err == nil {
			if json.unmarshal(data, &json_config) == nil {
				return json_config
			}
		}
	}

	return default_style

}

snapshot_directory :: proc(directory: string) -> bool {
	matches, err := filepath.glob(fmt.tprintf("%v/*", directory))

	if err != nil {
		fmt.eprintf("Error in globbing directory: %v", directory)
	}

	for match in matches {
		if strings.contains(match, ".odin") {
			snapshot_file(match) or_return
		}
	}

	for match in matches {
		if !strings.contains(match, ".snapshots") {
			if os.is_dir(match) {
				snapshot_directory(match) or_return
			}
		}
	}

	return true
}

sources_equal_normalized_lf :: proc(a: string, b: string) -> bool {
	a_scanner := scanner.Scanner{}
	scanner.init(&a_scanner, a)
	b_scanner := scanner.Scanner{}
	scanner.init(&b_scanner, b)
	for {
		a_ch := scanner.next(&a_scanner)
		b_ch := scanner.next(&b_scanner)
		if a_ch == scanner.EOF && b_ch == scanner.EOF {
			return true
		}

		if a_ch == '\r' {
			if scanner.peek(&a_scanner) == '\n' {
				a_ch = scanner.next(&a_scanner)
			}
		}
		if b_ch == '\r' {
			if scanner.peek(&b_scanner) == '\n' {
				b_ch = scanner.next(&b_scanner)
			}
		}

		if a_ch != b_ch {
			return false
		}
	}
}

snapshot_file :: proc(path: string) -> bool {
	fmt.printf("Testing snapshot %v", path)


	snapshot_path, _ := filepath.join(
		elems = {filepath.dir(path), "/.snapshots", filepath.base(path)},
		allocator = context.temp_allocator,
	)

	formatted, ok := format_file(path, context.temp_allocator)

	if !ok {
		fmt.eprintf("Format failed on file %v", path)
		return false
	}

	if os.exists(snapshot_path) {
		if snapshot_data, err := os.read_entire_file(snapshot_path, context.temp_allocator); err == nil {
			if !sources_equal_normalized_lf(string(snapshot_data), formatted) {
				fmt.eprintf("\nFormatted file was different from snapshot file: %v\n", snapshot_path)
				_ = os.write_entire_file(fmt.tprintf("%v_failed", snapshot_path), transmute([]u8)formatted)
				return false
			}
			os.remove(fmt.tprintf("%v_failed", snapshot_path))
		} else {
			fmt.eprintf("Failed to read snapshot file %v", snapshot_path)
			return false
		}
	} else {
		os.make_directory(filepath.dir(snapshot_path))
		if err := os.write_entire_file(snapshot_path, transmute([]byte)formatted); err != nil {
			fmt.eprintf("Failed to write snapshot file %v: %v", snapshot_path, err)
			return false
		}
	}

	config := read_config_file_or_default(path, context.temp_allocator)
	second_formatted, second_ok := format.format(path, formatted, config, {.Optional_Semicolons}, context.temp_allocator)
	if !second_ok {
		fmt.eprintf("\nSecond-pass format failed on file %v\n", path)
		return false
	}
	if !sources_equal_normalized_lf(formatted, second_formatted) {
		fmt.eprintf("\nSecond-pass format was not idempotent on file: %v\n", path)
		return false
	}

	fmt.print(" - SUCCESS \n")

	return true
}
