// diskpoff-tui: terminal UI for managing removable disks with lsblk and udisksctl.
package main

import tui "shared:ovisiotui"
import "core:fmt"
import "core:os"
import "core:terminal"

main :: proc() {
	os.exit(run())
}

run :: proc() -> int {
	if !terminal.is_terminal(os.stdin) || !terminal.is_terminal(os.stdout) {
		fmt.eprintln("diskpoff-tui must be run from an interactive terminal.")
		return 1
	}

	context.allocator = tui.memcheck_begin()

	cfg_dir := xdg_config_dir(context.temp_allocator)
	saved_theme: Maybe(tui.Theme)
	if cfg := load_config(cfg_dir); cfg.theme != "" {
		if th, ok := find_theme_by_name(cfg.theme); ok {
			saved_theme = th
		}
	}

	app: App
	app_init(&app, theme = saved_theme, config_dir = cfg_dir)
	defer app_destroy(&app)

	app_run(&app)
	return 0
}
