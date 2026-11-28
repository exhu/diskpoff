// diskpoff-tui: terminal UI for managing removable disks with lsblk and udisksctl.
package main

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

	if !terminal_enter() {
		message :: "Fatal error: cannot set up the terminal."
		log_error(message)
		fmt.eprintln(message)
		return 1
	}
	defer terminal_leave()

	app: App
	defer app_destroy(&app)

	app_run(&app)
	return 0
}
