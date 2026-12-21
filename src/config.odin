// User configuration: $XDG_CONFIG_HOME/diskpoff-tui/config, by default under ~/.config.
package main

import "core:fmt"
import "core:os"
import "core:strings"

CONFIG_FILE_NAME :: "config"

Config :: struct {
	theme: string,
}

// Returns "" if there is no place for the config. A relative XDG_CONFIG_HOME is ignored,
// as the XDG specification requires.
config_dir :: proc(config_home, home: string, allocator := context.temp_allocator) -> string {
	switch {
	case strings.has_prefix(config_home, "/"):
		return strings.concatenate({config_home, "/diskpoff-tui"}, allocator)
	case home != "":
		return strings.concatenate({home, "/.config/diskpoff-tui"}, allocator)
	}
	return ""
}

xdg_config_dir :: proc(allocator := context.temp_allocator) -> string {
	config_home := os.get_env("XDG_CONFIG_HOME", context.temp_allocator)
	home := os.get_env("HOME", context.temp_allocator)
	return config_dir(config_home, home, allocator)
}

parse_config :: proc(text: string, allocator := context.temp_allocator) -> Config {
	cfg: Config
	for line in strings.split_lines(text, context.temp_allocator) {
		trimmed := strings.trim_space(line)
		if trimmed == "" || strings.has_prefix(trimmed, "#") {
			continue
		}
		eq := strings.index_byte(trimmed, '=')
		if eq < 0 {
			continue
		}
		key := strings.trim_space(trimmed[:eq])
		val := strings.trim_space(trimmed[eq + 1:])
		if key == "theme" && val != "" {
			cfg.theme = strings.clone(val, allocator)
		}
	}
	return cfg
}

load_config :: proc(dir: string, allocator := context.temp_allocator) -> Config {
	if dir == "" {
		return {}
	}
	path := strings.concatenate({dir, "/", CONFIG_FILE_NAME}, context.temp_allocator)
	data, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil {
		return {}
	}
	return parse_config(string(data), allocator)
}

save_config :: proc(dir: string, cfg: Config) -> bool {
	if dir == "" {
		return false
	}
	_ = os.make_directory_all(dir) // fails if it exists; opening the file tells the truth

	path := strings.concatenate({dir, "/", CONFIG_FILE_NAME}, context.temp_allocator)
	file, err := os.open(path, {.Write, .Create, .Trunc})
	if err != nil {
		return false
	}
	defer os.close(file)

	content := fmt.tprintf("theme=%s\n", cfg.theme)
	_, write_err := os.write_string(file, content)
	return write_err == nil
}
