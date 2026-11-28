// Application state, table layout, drawing and key handling.
package main

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:slice"
import "core:strings"
import "core:terminal"
import "core:terminal/ansi"
import "core:unicode/utf8"

@(private = "file")
COLOR_NORMAL :: ansi.CSI + "0;37;44" + ansi.SGR // white on blue
@(private = "file")
COLOR_BRIGHT :: ansi.CSI + "0;1;97;44" + ansi.SGR // bright white on blue
@(private = "file")
COLOR_SELECTED :: ansi.CSI + "0;34;47" + ansi.SGR // blue on white
@(private = "file")
COLOR_STATUS :: ansi.CSI + "0;1;93;42" + ansi.SGR // yellow on green
@(private = "file")
COLOR_STATUS_ERROR :: ansi.CSI + "0;1;97;41" + ansi.SGR // white on red

// Commit the binary was built from, passed in by build.sh
@(private = "file")
VERSION :: #config(VERSION, "unknown")
@(private = "file")
TITLE :: " Removable Disks Manager (diskpoff-tui) " + VERSION + " "
@(private = "file")
HELP :: "[ J/K: Nav | Enter: Expand/Collapse | M: Mount | U: Unmount | P: Poweroff | R: Refresh | Q: Quit ] "

// How often the event loop looks for signals that arrived outside of poll()
@(private = "file")
EVENT_TIMEOUT_MS :: 200

Status_Type :: enum {
	Pending,
	Success,
	Error,
}

Row_Type :: enum {
	Device,
	Partition,
}

PASSPHRASE_CAPACITY :: 512

// A fixed buffer, so that growing it cannot leave copies of the passphrase behind
Passphrase :: struct {
	bytes:  [PASSPHRASE_CAPACITY]byte,
	length: int,
}

// Asking for the passphrases of one or more locked LUKS containers of a disk
Unlock_Prompt :: struct {
	active:      bool,
	// The disk as it was when M was pressed. All strings are owned.
	disk_path:   string,
	disk_name:   string,
	serial:      string,
	queue:       [dynamic]string, // containers still to ask for, the current one first
	mount_after: bool, // M on a disk row also mounts what was unlocked
	passphrase:  Passphrase,
}

Ui_Row :: struct {
	type:       Row_Type,
	disk_index: int,
	path:       string, // node device path, e.g. /dev/sdb or /dev/sdb1
	disk_path:  string, // path of the disk the row belongs to
	is_swap:    bool,
	is_locked:  bool, // locked LUKS container
	dev_col:    string,
	name_col:   string,
	serial_col: string,
	mnt_col:    string,
	state:      Subtree_State, // what is mounted or unlocked in this subtree
}

App :: struct {
	// `disks` lives in disk_arenas[active_arena]; a refresh fills the other one
	disk_arenas:    [2]virtual.Arena,
	active_arena:   int,
	disks:          []Disk_Info,
	expanded:       map[string]bool, // owns its keys
	rows_arena:     virtual.Arena,
	rows:           [dynamic]Ui_Row,
	selected:       int,
	scroll_offset:  int,
	status:         strings.Builder,
	status_type:    Status_Type,
	spinner_frame:  int,
	prompt:         Unlock_Prompt,
}

app_destroy :: proc(app: ^App) {
	close_prompt(app)
	for &arena in app.disk_arenas {
		virtual.arena_destroy(&arena)
	}
	virtual.arena_destroy(&app.rows_arena)
	for path in app.expanded {
		delete(path)
	}
	delete(app.expanded)
	strings.builder_destroy(&app.status)
}

// Changes the status line without logging, for messages that are shown again
@(private = "file")
show_status :: proc(app: ^App, type: Status_Type, message: string) {
	strings.builder_reset(&app.status)
	strings.write_string(&app.status, message)
	app.status_type = type
}

// Reports a new status. Errors also go to the log file.
@(private = "file")
set_status :: proc(app: ^App, type: Status_Type, message: string) {
	show_status(app, type, message)
	if type == .Error {
		log_error(message)
	}
}

@(private = "file")
set_result_status :: proc(app: ^App, result: Operation_Result) {
	set_status(app, .Success if result.success else .Error, result.message)
}

@(private = "file")
busy_handler :: proc(app: ^App) -> Busy {
	on_busy :: proc(data: rawptr, description: string) {
		app := (^App)(data)
		// This runs many times during one event, so release the memory right away
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()

		SPINNER := [?]string{"|", "/", "-", "\\"}
		app.spinner_frame = (app.spinner_frame + 1) % len(SPINNER)
		set_status(app, .Pending, fmt.tprintf("[%s] %s", SPINNER[app.spinner_frame], description))

		width, height := screen_size()
		frame := strings.builder_make(context.temp_allocator)
		draw_status_line(app, &frame, width, height)
		terminal_write(strings.to_string(frame))
	}
	return {callback = on_busy, data = app}
}

// ---- Rows ----

@(private = "file")
partition_description :: proc(part: Partition_Info, allocator: runtime.Allocator) -> string {
	context.allocator = allocator
	switch {
	case part.label != "":
		switch {
		case part.fstype != "" && part.size != "":
			return fmt.aprintf("%s (%s, %s)", part.label, part.fstype, part.size)
		case part.fstype != "" || part.size != "":
			return fmt.aprintf("%s (%s%s)", part.label, part.fstype, part.size)
		}
		return part.label
	case part.fstype != "" && part.size != "":
		return fmt.aprintf("%s (%s)", part.fstype, part.size)
	case part.fstype != "":
		return part.fstype
	case part.size != "":
		return part.size
	}
	return "-"
}

@(private = "file")
partition_mount_description :: proc(part: Partition_Info, allocator: runtime.Allocator) -> string {
	switch {
	case len(part.mountpoints) > 0:
		return strings.join(part.mountpoints, ", ", allocator)
	case part.type == "crypt" || (part.fstype == "crypto_LUKS" && len(part.children) > 0):
		return "[unlocked]"
	case part.fstype == "crypto_LUKS":
		return "[locked]"
	}
	return "[unmounted]"
}

@(private = "file")
append_partition_rows :: proc(app: ^App, parts: []Partition_Info, disk_index: int, prefix: string) {
	allocator := virtual.arena_allocator(&app.rows_arena)
	for part, i in parts {
		is_last := i + 1 == len(parts)
		branch := "└─ " if is_last else "├─ "
		continuation := "   " if is_last else "│  "

		append(&app.rows, Ui_Row {
			type = .Partition,
			disk_index = disk_index,
			path = part.path,
			disk_path = app.disks[disk_index].path,
			is_swap = is_swap_partition(part),
			is_locked = is_locked_luks(part),
			dev_col = strings.concatenate({prefix, branch, part.path}, allocator),
			name_col = strings.concatenate({" ", partition_description(part, allocator)}, allocator),
			serial_col = " -",
			mnt_col = strings.concatenate({" ", partition_mount_description(part, allocator)}, allocator),
			state = part.state,
		})

		if len(part.children) > 0 {
			child_prefix := strings.concatenate({prefix, continuation}, allocator)
			append_partition_rows(app, part.children, disk_index, child_prefix)
		}
	}
}

// Index of the row showing `path` on the disk `disk_path`, or -1
@(private = "file")
find_row :: proc(app: ^App, path, disk_path: string) -> int {
	for row, i in app.rows {
		if row.path == path && app.disks[row.disk_index].path == disk_path {
			return i
		}
	}
	return -1
}

// `app.disks` may already hold new data while the rows still show the old one.
// The selection stays on the same device, so that a following U or P cannot hit
// another one just because rows above it appeared or disappeared.
@(private = "file")
rebuild_rows :: proc(app: ^App) {
	selected_path, selected_disk_path: string
	if app.selected >= 0 && app.selected < len(app.rows) {
		row := app.rows[app.selected]
		selected_path = strings.clone(row.path, context.temp_allocator)
		selected_disk_path = strings.clone(row.disk_path, context.temp_allocator)
	}

	virtual.arena_free_all(&app.rows_arena)
	allocator := virtual.arena_allocator(&app.rows_arena)
	app.rows = make([dynamic]Ui_Row, allocator)

	for disk, i in app.disks {
		// Mark the disks on which U and P are refused
		tag := ""
		switch disk.protection {
		case .None:
		case .Internal:
			tag = "[internal] "
		case .System:
			tag = "[system] "
		}

		mnt_col := " 0"
		if total := total_mounted_or_unlocked(disk.state); total > 0 {
			mnt_col = fmt.aprintf(
				" %d (%d mnt, %d crypt)",
				total, disk.mounted_count, disk.crypt_unlocked_count,
				allocator = allocator,
			)
		}

		append(&app.rows, Ui_Row {
			type = .Device,
			disk_index = i,
			path = disk.path,
			disk_path = disk.path,
			dev_col = strings.concatenate({" ", disk.path}, allocator),
			name_col = strings.concatenate({" ", tag, disk.name}, allocator),
			serial_col = strings.concatenate({" ", disk.serial}, allocator),
			mnt_col = mnt_col,
			state = disk.state,
		})

		if app.expanded[disk.path] {
			append_partition_rows(app, disk.partitions, i, " ")
		}
	}

	// If the selected partition is gone, fall back to its disk
	index := find_row(app, selected_path, selected_disk_path)
	if index < 0 {
		index = find_row(app, selected_disk_path, selected_disk_path)
	}
	if index >= 0 {
		app.selected = index
	}
	app.selected = clamp(app.selected, 0, max(0, len(app.rows) - 1))
}

// ---- Actions ----

@(private = "file")
refresh_disks :: proc(app: ^App, preserve_status := false) -> bool {
	previous_message := strings.clone(strings.to_string(app.status), context.temp_allocator)
	previous_type := app.status_type

	next := 1 - app.active_arena
	virtual.arena_free_all(&app.disk_arenas[next])
	disks, error_message := fetch_disks(&app.disk_arenas[next], busy_handler(app))
	if error_message != "" {
		set_status(app, .Error, error_message)
		return false
	}

	// The rows still point into the old arena, so rebuild them before releasing it
	old := app.active_arena
	app.active_arena = next
	app.disks = disks
	rebuild_rows(app)
	virtual.arena_free_all(&app.disk_arenas[old])

	if preserve_status {
		show_status(app, previous_type, previous_message)
	} else {
		plural := "" if len(disks) == 1 else "s"
		set_status(app, .Success, fmt.tprintf("Disks refreshed (%d device%s found).", len(disks), plural))
	}
	return true
}

@(private = "file")
selected_row :: proc(app: ^App) -> (row: Ui_Row, ok: bool) {
	if app.selected < 0 || app.selected >= len(app.rows) {
		return {}, false
	}
	return app.rows[app.selected], true
}

@(private = "file")
move_selection :: proc(app: ^App, delta: int) {
	app.selected = clamp(app.selected + delta, 0, max(0, len(app.rows) - 1))
}

@(private = "file")
handle_enter :: proc(app: ^App) {
	row, ok := selected_row(app)
	if !ok || row.type != .Device {
		return
	}

	disk := app.disks[row.disk_index]
	expand := !app.expanded[disk.path]
	if disk.path in app.expanded {
		app.expanded[disk.path] = expand
	} else {
		app.expanded[strings.clone(disk.path)] = expand
	}
	rebuild_rows(app)

	if expand && len(disk.partitions) == 0 {
		set_status(app, .Success, fmt.tprintf("Device %s expanded (no partitions).", disk.path))
	} else {
		state := "expanded" if expand else "collapsed"
		set_status(app, .Success, fmt.tprintf("Device %s %s.", disk.path, state))
	}
}

// Queries the disks again before an operation, and returns the selected row in the
// fresh list. The list on screen may be old, and a name like /dev/sdb may meanwhile
// belong to another disk, which must not be operated on.
@(private = "file")
refresh_selected_row :: proc(app: ^App) -> (row: Ui_Row, ok: bool) {
	old := selected_row(app) or_return
	old_disk := app.disks[old.disk_index]
	// The refresh releases the old strings
	path := strings.clone(old.path, context.temp_allocator)
	disk_path := strings.clone(old.disk_path, context.temp_allocator)
	name := strings.clone(old_disk.name, context.temp_allocator)
	serial := strings.clone(old_disk.serial, context.temp_allocator)

	refresh_disks(app) or_return

	if index := find_row(app, path, disk_path); index >= 0 {
		row = app.rows[index]
		disk := app.disks[row.disk_index]
		if disk.name == name && disk.serial == serial {
			return row, true
		}
	}
	set_status(app, .Error, fmt.tprintf("%s has changed or is gone, nothing was done.", path))
	return {}, false
}

// Edits the passphrase according to a typed key
passphrase_edit :: proc(passphrase: ^Passphrase, char: rune) {
	switch char {
	case 0x08, 0x7f: // Backspace removes a whole character
		if passphrase.length > 0 {
			_, size := utf8.decode_last_rune(passphrase.bytes[:passphrase.length])
			passphrase.length -= size
			mem.zero_explicit(&passphrase.bytes[passphrase.length], size)
		}
	case 0x15: // Ctrl+U
		passphrase_wipe(passphrase)
	case:
		if char < 0x20 || (char >= 0x80 && char <= 0x9f) {
			return
		}
		encoded, size := utf8.encode_rune(char)
		if passphrase.length + size <= len(passphrase.bytes) {
			copy(passphrase.bytes[passphrase.length:], encoded[:size])
			passphrase.length += size
		}
		mem.zero_explicit(&encoded, len(encoded))
	}
}

passphrase_wipe :: proc(passphrase: ^Passphrase) {
	mem.zero_explicit(passphrase, size_of(Passphrase))
}

@(private = "file")
close_prompt :: proc(app: ^App) {
	prompt := &app.prompt
	passphrase_wipe(&prompt.passphrase)
	delete(prompt.disk_path)
	delete(prompt.disk_name)
	delete(prompt.serial)
	for path in prompt.queue {
		delete(path)
	}
	delete(prompt.queue)
	prompt^ = {}
}

@(private = "file")
open_prompt :: proc(app: ^App, disk: Disk_Info, containers: []string, mount_after: bool) {
	close_prompt(app)
	prompt := &app.prompt
	prompt.active = true
	prompt.disk_path = strings.clone(disk.path)
	prompt.disk_name = strings.clone(disk.name)
	prompt.serial = strings.clone(disk.serial)
	prompt.mount_after = mount_after
	for path in containers {
		append(&prompt.queue, strings.clone(path))
	}
}

// The disk the prompt was opened for, unless it is gone or another one took its path
@(private = "file")
prompt_disk :: proc(app: ^App) -> (disk: Disk_Info, ok: bool) {
	for candidate in app.disks {
		if candidate.path == app.prompt.disk_path {
			same := candidate.name == app.prompt.disk_name && candidate.serial == app.prompt.serial
			return candidate, same
		}
	}
	return {}, false
}

// Whether `path` is still a locked container of this disk
@(private = "file")
is_still_locked :: proc(disk: Disk_Info, path: string) -> bool {
	locked := make([dynamic]string, context.temp_allocator)
	collect_locked_for_disk(disk, &locked)
	return slice.contains(locked[:], path)
}

// Goes on to the next container, or closes the prompt
@(private = "file")
advance_prompt :: proc(app: ^App) {
	prompt := &app.prompt
	passphrase_wipe(&prompt.passphrase)
	delete(prompt.queue[0])
	ordered_remove(&prompt.queue, 0)

	// Containers that were meanwhile unlocked or removed are dropped
	if disk, ok := prompt_disk(app); ok {
		for len(prompt.queue) > 0 && !is_still_locked(disk, prompt.queue[0]) {
			delete(prompt.queue[0])
			ordered_remove(&prompt.queue, 0)
		}
	}

	if len(prompt.queue) == 0 {
		close_prompt(app)
	} else {
		prompt.active = true
	}
}

// Unlocks the current container, and mounts its content after M on a disk row
@(private = "file")
unlock_current :: proc(app: ^App) -> (ok: bool) {
	path := strings.clone(app.prompt.queue[0], context.temp_allocator)
	gone := fmt.tprintf("%s has changed or is gone, nothing was done.", path)

	refresh_disks(app) or_return
	disk, same := prompt_disk(app)
	if !same || !is_still_locked(disk, path) {
		set_status(app, .Error, gone)
		return false
	}

	passphrase := &app.prompt.passphrase
	result := unlock_device(path, passphrase.bytes[:passphrase.length], busy_handler(app))
	passphrase_wipe(passphrase)
	set_result_status(app, result)
	refresh_disks(app, preserve_status = true) or_return
	if !result.success || !app.prompt.mount_after {
		return result.success
	}

	fresh, still_there := prompt_disk(app)
	if !still_there {
		set_status(app, .Error, fmt.tprintf("%s has changed or is gone, nothing was mounted.", path))
		return false
	}

	// A container directly on a disk has no partition entry, but its content does
	mounted: Operation_Result
	if fresh.path == path {
		mounted = mount_disk_partitions(fresh, busy_handler(app))
	} else {
		part := find_partition(fresh.partitions, path) or_return
		mounted = mount_partition_tree(part, busy_handler(app))
	}
	set_result_status(app, mounted)
	refresh_disks(app, preserve_status = true) or_return
	return mounted.success
}

// Any failure ends the prompt
@(private = "file")
submit_passphrase :: proc(app: ^App) {
	// The status line shows the running command in the meantime
	app.prompt.active = false
	if unlock_current(app) {
		advance_prompt(app)
	} else {
		close_prompt(app)
	}
}

// Returns true if an operation ran
@(private = "file")
handle_prompt_key :: proc(app: ^App, key: Key) -> bool {
	#partial switch key.code {
	case .Escape:
		set_status(app, .Success, fmt.tprintf("Skipped unlocking %s.", app.prompt.queue[0]))
		advance_prompt(app)
	case .Enter:
		if app.prompt.passphrase.length > 0 {
			submit_passphrase(app)
			return true
		}
	case .Char:
		passphrase_edit(&app.prompt.passphrase, key.char)
	}
	return false
}

// M on a disk row: mounts what it can, then asks for the locked containers
@(private = "file")
handle_mount_disk :: proc(app: ^App, disk: Disk_Info) {
	// The refresh releases `disk`
	path := strings.clone(disk.path, context.temp_allocator)
	name := strings.clone(disk.name, context.temp_allocator)
	serial := strings.clone(disk.serial, context.temp_allocator)

	result := mount_disk_partitions(disk, busy_handler(app))
	set_result_status(app, result)
	if !refresh_disks(app, preserve_status = true) || !result.success {
		return
	}

	for fresh in app.disks {
		if fresh.path == path && fresh.name == name && fresh.serial == serial {
			locked := make([dynamic]string, context.temp_allocator)
			collect_locked_for_disk(fresh, &locked)
			if len(locked) > 0 {
				open_prompt(app, fresh, locked[:], mount_after = true)
			}
			return
		}
	}
}

@(private = "file")
handle_mount :: proc(app: ^App) {
	row, ok := refresh_selected_row(app)
	if !ok {
		return
	}

	disk := app.disks[row.disk_index]
	switch row.type {
	case .Device:
		handle_mount_disk(app, disk)
		return
	case .Partition:
		part, found := find_partition(disk.partitions, row.path)
		switch {
		case row.is_swap:
			set_status(app, .Error, fmt.tprintf("Cannot mount %s: it is a swap partition.", row.path))
			return
		case row.is_locked:
			open_prompt(app, disk, {row.path}, mount_after = false)
			return
		case found && len(part.children) > 0:
			// An unlocked LUKS container or an LVM volume: mount what is below it
			set_result_status(app, mount_partition_tree(part, busy_handler(app)))
		case slice.contains(row.state.mount_paths[:], row.path):
			set_status(app, .Success, fmt.tprintf("Partition %s is already mounted.", row.path))
			return
		case:
			set_result_status(app, mount_single_partition(row.path, busy_handler(app)))
		}
	}
	refresh_disks(app, preserve_status = true)
}

@(private = "file")
handle_unmount :: proc(app: ^App) {
	row, ok := refresh_selected_row(app)
	if !ok {
		return
	}

	disk := app.disks[row.disk_index]
	switch row.type {
	case .Device:
		set_result_status(app, unmount_and_lock_disk(disk, busy_handler(app)))
	case .Partition:
		if row.is_swap {
			set_status(app, .Error, fmt.tprintf("Cannot unmount %s: swap partitions are protected.", row.path))
			return
		}
		set_result_status(app, unmount_and_lock_partition(disk, row.path, row.state, busy_handler(app)))
	}
	refresh_disks(app, preserve_status = true)
}

@(private = "file")
handle_power_off :: proc(app: ^App) {
	row, ok := refresh_selected_row(app)
	if !ok {
		return
	}
	// Powers off the parent disk even when a partition is selected
	set_result_status(app, power_off_disk(app.disks[row.disk_index], busy_handler(app)))
	refresh_disks(app, preserve_status = true)
}

// ---- Drawing ----

Column_Layout :: struct {
	dev, name, serial, mnt: int,
}

column_layout :: proc(total_width: int) -> Column_Layout {
	dev := max(16, min(32, total_width * 25 / 100))
	serial := max(12, min(20, total_width * 18 / 100))
	mnt := max(18, min(35, total_width * 28 / 100))

	// 3 separators + 2 border columns = 5 consumed width units
	name := total_width - 2 - (dev + serial + mnt + 3)
	if name < 12 {
		name = 12
		dev = max(10, total_width - 2 - (name + serial + mnt + 3))
	}
	return {dev, name, serial, mnt}
}

// Cuts `s` to at most `width` characters.
@(private = "file")
clip :: proc(s: string, width: int) -> string {
	count := 0
	for _, offset in s {
		if count >= width {
			return s[:offset]
		}
		count += 1
	}
	return s
}

// Makes `s` exactly `width` characters long, marking truncation with "...".
truncate_or_pad :: proc(s: string, width: int, allocator := context.temp_allocator) -> string {
	if width <= 0 {
		return ""
	}
	length := utf8.rune_count_in_string(s)
	if length > width {
		if width > 3 {
			return strings.concatenate({clip(s, width - 3), "..."}, allocator)
		}
		return clip(s, width)
	}
	b := strings.builder_make(allocator)
	strings.write_string(&b, s)
	write_repeated(&b, " ", width - length)
	return strings.to_string(b)
}

@(private = "file")
write_repeated :: proc(b: ^strings.Builder, s: string, count: int) {
	for _ in 0 ..< count {
		strings.write_string(b, s)
	}
}

@(private = "file")
move_to :: proc(b: ^strings.Builder, x, y: int) {
	fmt.sbprintf(b, ansi.CSI + "%d;%d" + ansi.CUP, y + 1, x + 1)
}

@(private = "file")
screen_size :: proc() -> (width, height: int) {
	ok: bool
	width, height, ok = terminal.get_terminal_size()
	if !ok {
		return 80, 24
	}
	return
}

@(private = "file")
draw_status_line :: proc(app: ^App, frame: ^strings.Builder, width, height: int) {
	if width <= 0 || height <= 0 {
		return
	}
	move_to(frame, 0, height - 1)
	message: string
	if app.prompt.active {
		// The hint comes first, so that a long passphrase cannot push it off the line
		passphrase := &app.prompt.passphrase
		count := utf8.rune_count(passphrase.bytes[:passphrase.length])
		mask := strings.repeat("*", count, context.temp_allocator)
		escape := "Skip" if len(app.prompt.queue) > 1 else "Cancel"
		message = fmt.tprintf(
			" [Enter: Unlock | Esc: %s] Passphrase for %s: %s",
			escape, app.prompt.queue[0], mask,
		)
		strings.write_string(frame, COLOR_STATUS)
	} else {
		message = strings.concatenate({" ", strings.to_string(app.status)}, context.temp_allocator)
		strings.write_string(frame, COLOR_STATUS_ERROR if app.status_type == .Error else COLOR_STATUS)
	}
	strings.write_string(frame, truncate_or_pad(message, width))
	strings.write_string(frame, COLOR_NORMAL)
}

// A horizontal line of the table, with `joint` at the column boundaries
@(private = "file")
draw_border :: proc(frame: ^strings.Builder, y, width: int, cols: Column_Layout, left, joint, right: string) {
	inner := strings.builder_make(context.temp_allocator)
	for column_width, i in ([?]int{cols.dev, cols.name, cols.serial, cols.mnt}) {
		if i > 0 {
			strings.write_string(&inner, joint)
		}
		write_repeated(&inner, BOX_H, column_width)
	}

	move_to(frame, 0, y)
	strings.write_string(frame, left)
	strings.write_string(frame, clip(strings.to_string(inner), width - 2))
	move_to(frame, width - 1, y)
	strings.write_string(frame, right)
}

@(private = "file")
join_cells :: proc(cols: Column_Layout, dev, name, serial, mnt: string) -> string {
	return strings.concatenate(
		{
			truncate_or_pad(dev, cols.dev), BOX_DIVIDER,
			truncate_or_pad(name, cols.name), BOX_DIVIDER,
			truncate_or_pad(serial, cols.serial), BOX_DIVIDER,
			truncate_or_pad(mnt, cols.mnt),
		},
		context.temp_allocator,
	)
}

// A line between the left and right borders, filled up to the frame width
@(private = "file")
draw_framed_line :: proc(frame: ^strings.Builder, y, width: int, text, color: string) {
	move_to(frame, 0, y)
	strings.write_string(frame, COLOR_NORMAL)
	strings.write_string(frame, BOX_V)
	strings.write_string(frame, color)
	strings.write_string(frame, truncate_or_pad(text, width - 2))
	strings.write_string(frame, COLOR_NORMAL)
	move_to(frame, width - 1, y)
	strings.write_string(frame, BOX_V)
}

@(private = "file")
update_scroll_offset :: proc(app: ^App, view_height: int) {
	if app.selected < app.scroll_offset {
		app.scroll_offset = app.selected
	} else if app.selected >= app.scroll_offset + view_height {
		app.scroll_offset = app.selected - view_height + 1
	}
}

@(private = "file")
draw :: proc(app: ^App) {
	width, height := screen_size()
	frame := strings.builder_make(context.temp_allocator)
	defer terminal_write(strings.to_string(frame))

	strings.write_string(&frame, COLOR_NORMAL + ansi.CSI + "2" + ansi.ED)

	if width < 20 || height < 6 {
		move_to(&frame, 0, 0)
		strings.write_string(&frame, "Window too small")
		draw_status_line(app, &frame, width, height)
		return
	}

	frame_top := 1
	frame_bottom := height - 2
	view_height := max(1, frame_bottom - frame_top + 1 - 4)
	cols := column_layout(width)

	update_scroll_offset(app, view_height)

	// Title bar
	spacing := max(0, width - len(TITLE) - len(HELP))
	title := strings.concatenate(
		{TITLE, truncate_or_pad("", spacing), HELP},
		context.temp_allocator,
	)
	move_to(&frame, 0, 0)
	strings.write_string(&frame, COLOR_BRIGHT)
	strings.write_string(&frame, clip(title, width))
	strings.write_string(&frame, COLOR_NORMAL)

	// Table header
	draw_border(&frame, frame_top, width, cols, BOX_TOP_LEFT, BOX_DIVIDER_T_DOWN, BOX_TOP_RIGHT)
	header := join_cells(cols, " Device", " Model / Name", " Serial", " Mounted / Crypt")
	draw_framed_line(&frame, frame_top + 1, width, clip(header, width - 2), COLOR_BRIGHT)
	draw_border(&frame, frame_top + 2, width, cols, BOX_T_RIGHT, BOX_DIVIDER_CROSS, BOX_T_LEFT)

	// Data rows
	for line in 0 ..< view_height {
		index := app.scroll_offset + line
		text := ""
		color := COLOR_NORMAL
		switch {
		case len(app.rows) == 0:
			if line == 0 {
				text = "  (No active disk devices found. Press R to refresh)"
			}
		case index < len(app.rows):
			row := app.rows[index]
			text = join_cells(cols, row.dev_col, row.name_col, row.serial_col, row.mnt_col)
			if index == app.selected {
				color = COLOR_SELECTED
			}
		}
		draw_framed_line(&frame, frame_top + 3 + line, width, text, color)
	}

	draw_border(&frame, frame_bottom, width, cols, BOX_BOTTOM_LEFT, BOX_H, BOX_BOTTOM_RIGHT)
	draw_status_line(app, &frame, width, height)
}

// ---- Event loop ----

// Keys that run an operation. Anything typed while it runs is thrown away.
@(private = "file")
is_operation_key :: proc(key: Key) -> bool {
	if key.code != .Char {
		return false
	}
	switch key.char {
	case 'm', 'M', 'u', 'U', 'p', 'P':
		return true
	}
	return false
}

// Returns false in `keep_running` when the application should quit. `ran_operation`
// means that keys typed in the meantime must be thrown away.
@(private = "file")
handle_key :: proc(app: ^App, key: Key) -> (keep_running, ran_operation: bool) {
	if app.prompt.active {
		ran_operation = handle_prompt_key(app, key)
		draw(app)
		return true, ran_operation
	}

	_, height := screen_size()
	page_step := max(1, height - 6)

	switch key.code {
	case .Escape:
		return false, false
	case .Down:
		move_selection(app, 1)
	case .Up:
		move_selection(app, -1)
	case .Page_Down:
		move_selection(app, page_step)
	case .Page_Up:
		move_selection(app, -page_step)
	case .Home:
		move_selection(app, -len(app.rows))
	case .End:
		move_selection(app, len(app.rows))
	case .Enter:
		handle_enter(app)
	case .Char:
		switch key.char {
		case 'q', 'Q':
			return false, false
		case 'j', 'J':
			move_selection(app, 1)
		case 'k', 'K':
			move_selection(app, -1)
		case 'm', 'M':
			handle_mount(app)
		case 'u', 'U':
			handle_unmount(app)
		case 'p', 'P':
			handle_power_off(app)
		case 'r', 'R':
			refresh_disks(app)
		case:
			return true, false
		}
	case .Unknown:
		return true, false
	}

	draw(app)
	return true, is_operation_key(key)
}

app_run :: proc(app: ^App) {
	set_status(app, .Success, "Ready.")
	draw(app)
	refresh_disks(app)
	draw(app)

	keys: [dynamic]Key
	defer delete(keys)

	for !quit_requested() {
		clear(&keys)
		read_keys(&keys, EVENT_TIMEOUT_MS) or_break
		if take_resize() {
			draw(app)
		}
		for key in keys {
			if quit_requested() {
				return
			}
			keep_running, ran_operation := handle_key(app, key)
			if !keep_running {
				return
			}
			if ran_operation {
				// The user has not seen the result yet, so do not act on older keys
				discard_input()
				break
			}
		}
		free_all(context.temp_allocator)
	}
}
