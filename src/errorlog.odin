// The error log: $XDG_STATE_HOME/diskpoff-tui/errors.log, by default under ~/.local/state.
package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"

// Returns "" if there is no place for the log. A relative XDG_STATE_HOME is ignored,
// as the XDG specification requires.
error_log_dir :: proc(state_home, home: string, allocator := context.temp_allocator) -> string {
	switch {
	case strings.has_prefix(state_home, "/"):
		return strings.concatenate({state_home, "/diskpoff-tui"}, allocator)
	case home != "":
		return strings.concatenate({home, "/.local/state/diskpoff-tui"}, allocator)
	}
	return ""
}

// Appends a line with a UTC timestamp, creating the directory if needed
append_to_log :: proc(dir, message: string) -> bool {
	_ = os.make_directory_all(dir) // fails if it exists; opening the file tells the truth

	path := strings.concatenate({dir, "/errors.log"}, context.temp_allocator)
	file, err := os.open(path, {.Write, .Create, .Append})
	if err != nil {
		return false
	}
	defer os.close(file)

	now := time.now()
	year, month, day := time.date(now)
	hour, minute, second := time.clock(now)
	line := fmt.tprintf(
		"%04d-%02d-%02dT%02d:%02d:%02dZ %s\n",
		year, int(month), day, hour, minute, second, message,
	)
	_, write_err := os.write_string(file, line)
	return write_err == nil
}

// A failure to write the log is ignored: the error is on the screen anyway
log_error :: proc(message: string) {
	state_home := os.get_env("XDG_STATE_HOME", context.temp_allocator)
	home := os.get_env("HOME", context.temp_allocator)
	if dir := error_log_dir(state_home, home); dir != "" {
		_ = append_to_log(dir, message)
	}
}
