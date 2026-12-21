// Application state, table layout, ovisiotui widgets, dialogs and event loop.
package main

import tui "shared:ovisiotui"
import "base:runtime"
import "core:fmt"
import "core:mem/virtual"
import "core:slice"
import "core:strings"

// Commit the binary was built from, passed in by Makefile
@(private = "file")
VERSION :: #config(VERSION, "unknown")
@(private = "file")
TITLE :: "Removable Disks Manager (diskpoff-tui) " + VERSION

@(private = "file")
HELP_TEXT :: `Navigation:
  Up / Down, J / K      Move selection
  PgUp / PgDn           Move by a page
  Home / End            Jump to first or last row
  Enter / Double-click  Expand or collapse device

Actions:
  M                     Mount device/partition or unlock LUKS
  U                     Unmount and lock device or partition
  P                     Unmount, lock and power off device
  R                     Refresh device list
  F10                   Open menu bar
  F1                    Show this help
  Q / Esc / Ctrl+C      Quit

Mouse: click rows, scroll wheel, scrollbar, menus and status bar.`

PASSPHRASE_CAPACITY :: 512

CMD_EXPAND :: 100
CMD_MOUNT :: 101
CMD_UNMOUNT :: 102
CMD_POWER_OFF :: 103
CMD_REFRESH :: 104
CMD_QUIT :: 105
CMD_HELP :: 106
CMD_ABOUT :: 107
CMD_THEME_BASE :: 200

Status_Type :: enum {
	Pending,
	Success,
	Error,
}

Row_Type :: enum {
	Device,
	Partition,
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
	// ovisiotui models (must outlive `tui_app`)
	header_model:  tui.Text_Model,
	status_model:  tui.Text_Model,
	list_model:    tui.List_Model,
	theme_checks:  [len(tui.BUILTIN_THEMES)]tui.Bool_Model,

	// ovisiotui application and widget references (owned by `tui_app.desktop`)
	tui_app:       tui.App,
	pane:          ^tui.Pane,
	header_label:  ^tui.Label,
	list_box:      ^tui.List_Box,
	status_label:  ^tui.Label,

	// `disks` lives in disk_arenas[active_arena]; a refresh fills the other one
	disk_arenas:   [2]virtual.Arena,
	active_arena:  int,
	disks:         []Disk_Info,
	expanded:      map[string]bool, // owns its keys
	rows_arena:    virtual.Arena,
	rows:          [dynamic]Ui_Row,
	status_raw:    strings.Builder,
	status_type:   Status_Type,
	spinner_frame: int,
	last_table_w:  int,
	last_has_bar:  bool,
	active_theme:  int,
	config_dir:    string, // owned; empty disables config persistence
}

find_theme_by_name :: proc(name: string) -> (theme: tui.Theme, ok: bool) {
	if name == "" {
		return {}, false
	}
	for make_theme in tui.BUILTIN_THEMES {
		t := make_theme()
		if t.name == name {
			return t, true
		}
	}
	return {}, false
}

app_init :: proc(
	app: ^App,
	backend: Maybe(tui.Backend) = nil,
	theme: Maybe(tui.Theme) = nil,
	config_dir: string = "",
) {
	if config_dir != "" {
		app.config_dir = strings.clone(config_dir)
	}
	tui.text_model_init(&app.header_model)
	tui.text_model_init(&app.status_model)
	tui.list_model_init(&app.list_model)

	selected_name := tui.turbo_vision().name
	if th, ok := theme.?; ok {
		selected_name = th.name
	}
	theme_items: [len(tui.BUILTIN_THEMES)]tui.Menu_Item
	for make_theme, i in tui.BUILTIN_THEMES {
		t := make_theme()
		is_active := t.name == selected_name
		if is_active {
			app.active_theme = i
		}
		tui.bool_model_init(&app.theme_checks[i], is_active)
		theme_items[i] = {
			text    = t.name,
			id      = CMD_THEME_BASE + i,
			checked = &app.theme_checks[i],
		}
	}

	tui.app_init(&app.tui_app, backend, theme)

	app.header_label = tui.new_label(&app.header_model)
	app.header_label.plain = true
	app.header_label.stretch = true

	app.list_box = tui.new_list_box(&app.list_model)
	app.list_box.id = CMD_EXPAND
	app.list_box.no_typeahead = true

	app.status_label = tui.new_label(&app.status_model)
	app.status_label.plain = true
	app.status_label.stretch = true

	body := tui.vbox(0)
	tui.add(body, app.header_label)
	tui.add(body, tui.new_separator())
	tui.add(body, app.list_box, 1)
	tui.add(body, tui.new_separator())
	tui.add(body, app.status_label)

	app.pane = tui.new_pane(TITLE, body)
	app.pane.pad_x = 0
	app.pane.pad_y = 0
	tui.desktop_set_root(app.tui_app.desktop, app.pane)

	tui.desktop_set_menu(
		app.tui_app.desktop,
		tui.new_menu_bar(
			{
				{
					"~D~evice",
					{
						{text = "~E~xpand / Collapse", id = CMD_EXPAND, shortcut = "Enter"},
						{text = "~M~ount / Unlock", id = CMD_MOUNT, shortcut = "M"},
						{text = "~U~nmount / Lock", id = CMD_UNMOUNT, shortcut = "U"},
						{text = "~P~ower off", id = CMD_POWER_OFF, shortcut = "P"},
						tui.MENU_SEPARATOR,
						{text = "~R~efresh", id = CMD_REFRESH, shortcut = "R"},
						tui.MENU_SEPARATOR,
						{text = "~Q~uit", id = CMD_QUIT, shortcut = "Q"},
					},
				},
				{"~T~heme", theme_items[:]},
				{
					"~H~elp",
					{
						{text = "~K~eybindings", id = CMD_HELP, shortcut = "F1"},
						{text = "~A~bout", id = CMD_ABOUT},
					},
				},
			},
		),
	)

	tui.desktop_set_status(
		app.tui_app.desktop,
		tui.new_status_bar(
			{
				{"~Enter~ Expand", .None, CMD_EXPAND},
				{"~M~ Mount", .None, CMD_MOUNT},
				{"~U~ Unmount", .None, CMD_UNMOUNT},
				{"~P~ Poweroff", .None, CMD_POWER_OFF},
				{"~R~ Refresh", .None, CMD_REFRESH},
				{"~Q~ Quit", .None, CMD_QUIT},
			},
		),
	)

	tui.app_focus(&app.tui_app, app.list_box)
	apply_styles(app)
	format_table(app, 0)
}

app_destroy :: proc(app: ^App) {
	// Destroy ovisiotui app first so widgets release references before models are freed
	tui.app_destroy(&app.tui_app)
	tui.text_model_destroy(&app.header_model)
	tui.text_model_destroy(&app.status_model)
	tui.list_model_destroy(&app.list_model)

	for &arena in app.disk_arenas {
		virtual.arena_destroy(&arena)
	}
	virtual.arena_destroy(&app.rows_arena)
	for path in app.expanded {
		delete(path)
	}
	delete(app.expanded)
	delete(app.config_dir)
	strings.builder_destroy(&app.status_raw)
}

@(private = "file")
apply_styles :: proc(app: ^App) {
	th := tui.app_theme(&app.tui_app)
	header_st := th.window
	header_st.attrs += {.Bold}
	app.header_label.has_style = true
	app.header_label.style = header_st

	app.status_label.has_style = true
	switch app.status_type {
	case .Error:
		app.status_label.style = th.error
	case .Pending:
		pending_st := th.status
		pending_st.attrs += {.Bold}
		app.status_label.style = pending_st
	case .Success:
		app.status_label.style = th.window
	}
}

// Changes the status line without logging, for messages that are shown again
@(private = "file")
show_status :: proc(app: ^App, type: Status_Type, message: string) {
	strings.builder_reset(&app.status_raw)
	strings.write_string(&app.status_raw, message)
	app.status_type = type
	apply_styles(app)
	tui.text_model_set(
		&app.status_model,
		strings.concatenate({" ", message}, context.temp_allocator),
	)
}

// Reports a new status. Errors also go to the log file.
@(private = "file")
set_status :: proc(app: ^App, type: Status_Type, message: string) {
	show_status(app, type, message)
	if type == .Error && !tui.app_quit_requested(&app.tui_app) {
		log_error(message)
	}
}

@(private = "file")
set_result_status :: proc(app: ^App, result: Operation_Result) {
	set_status(app, .Success if result.success else .Error, result.message)
}

@(private = "file")
busy_handler :: proc(app: ^App) -> Busy {
	on_cancelled :: proc(data: rawptr) -> bool {
		app := (^App)(data)
		return tui.app_drain_input(&app.tui_app)
	}
	on_busy :: proc(data: rawptr, description: string) {
		app := (^App)(data)
		if tui.app_drain_input(&app.tui_app) {
			return
		}
		// This runs many times during one event, so release the memory right away
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()

		SPINNER := [?]string{"|", "/", "-", "\\"}
		app.spinner_frame = (app.spinner_frame + 1) % len(SPINNER)
		show_status(app, .Pending, fmt.tprintf("[%s] %s", SPINNER[app.spinner_frame], description))
		sync_table_layout(app)
		tui.app_draw(&app.tui_app)
	}
	return {callback = on_busy, cancelled = on_cancelled, data = app}
}

// ---- Table formatting & rows ----

Column_Layout :: struct {
	dev, name, serial, mnt: int,
}

column_layout :: proc(total_width: int) -> Column_Layout {
	dev := max(16, min(32, total_width * 25 / 100))
	serial := max(12, min(20, total_width * 18 / 100))
	mnt := max(18, min(35, total_width * 28 / 100))

	// 3 single-cell column dividers consume 3 width units
	name := total_width - (dev + serial + mnt + 3)
	if name < 12 {
		name = 12
		dev = max(10, total_width - (name + serial + mnt + 3))
	}
	return {dev, name, serial, mnt}
}

// Cuts `s` to at most `width` display columns.
@(private = "file")
clip :: proc(s: string, width: int) -> string {
	used := 0
	for r, offset in s {
		w := tui.char_width(r)
		if used + w > width {
			return s[:offset]
		}
		used += w
	}
	return s
}

@(private = "file")
write_repeated :: proc(b: ^strings.Builder, s: string, count: int) {
	for _ in 0 ..< count {
		strings.write_string(b, s)
	}
}

// Makes `s` exactly `width` display columns wide, marking truncation with "...".
truncate_or_pad :: proc(s: string, width: int, allocator := context.temp_allocator) -> string {
	if width <= 0 {
		return ""
	}
	length := tui.text_width(s)
	if length > width {
		b := strings.builder_make(allocator)
		if width > 3 {
			clipped := clip(s, width - 3)
			strings.write_string(&b, clipped)
			strings.write_string(&b, "...")
			write_repeated(&b, " ", width - 3 - tui.text_width(clipped))
		} else {
			clipped := clip(s, width)
			strings.write_string(&b, clipped)
			write_repeated(&b, " ", width - tui.text_width(clipped))
		}
		return strings.to_string(b)
	}
	b := strings.builder_make(allocator)
	strings.write_string(&b, s)
	write_repeated(&b, " ", width - length)
	return strings.to_string(b)
}

@(private = "file")
column_divider :: proc(app: ^App) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_rune(&b, tui.app_theme(&app.tui_app).glyphs.single.v)
	return strings.to_string(b)
}

@(private = "file")
is_ascii_theme :: proc(app: ^App) -> bool {
	return tui.app_theme(&app.tui_app).glyphs.single.v < 128
}

@(private = "file")
padded_cell :: proc(s: string, width: int) -> string {
	if width <= 0 {
		return ""
	}
	return strings.concatenate({" ", truncate_or_pad(s, width - 1)}, context.temp_allocator)
}

@(private = "file")
join_cells :: proc(cols: Column_Layout, dev, name, serial, mnt, divider: string) -> string {
	return strings.concatenate(
		{
			truncate_or_pad(dev, cols.dev), divider,
			padded_cell(name, cols.name), divider,
			padded_cell(serial, cols.serial), divider,
			padded_cell(mnt, cols.mnt),
		},
		context.temp_allocator,
	)
}

@(private = "file")
table_text_width :: proc(app: ^App) -> (width: int, has_bar: bool) {
	item_count := max(1, len(app.rows))
	if app.list_box != nil && app.list_box.rect.w > 0 {
		has_bar = item_count > app.list_box.rect.h && app.list_box.rect.h >= 3
		width = max(0, app.list_box.rect.w - 1 - (has_bar ? 1 : 0))
		return
	}
	width = max(0, tui.app_screen_size(&app.tui_app).w - 3)
	return
}

@(private = "file")
format_table :: proc(app: ^App, selected: int) {
	width, has_bar := table_text_width(app)
	app.last_table_w = width
	app.last_has_bar = has_bar

	cols := column_layout(width)
	div := column_divider(app)

	// Leading space matches List_Box's 1-cell left margin so column dividers align
	header := strings.concatenate(
		{" ", join_cells(cols, "Device", "Model / Name", "Serial", "Mounted / Crypt", div)},
		context.temp_allocator,
	)
	tui.text_model_set(&app.header_model, header)

	items := make([dynamic]string, 0, max(1, len(app.rows)), context.temp_allocator)
	if len(app.rows) == 0 {
		append(&items, "(No active disk devices found. Press R to refresh)")
	} else {
		for row in app.rows {
			append(&items, join_cells(cols, row.dev_col, row.name_col, row.serial_col, row.mnt_col, div))
		}
	}

	tui.list_model_set_items(&app.list_model, items[:], keep_scroll = true)
	tui.list_model_set_selected(&app.list_model, clamp(selected, 0, max(0, len(app.rows) - 1)))
}

@(private = "file")
sync_table_layout :: proc(app: ^App) {
	width, has_bar := table_text_width(app)
	if width != app.last_table_w || has_bar != app.last_has_bar {
		format_table(app, app.list_model.selected)
	}
}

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
	ascii := is_ascii_theme(app)
	for part, i in parts {
		is_last := i + 1 == len(parts)
		branch, continuation: string
		if ascii {
			branch = "+-"
			continuation = "   " if is_last else "|  "
		} else {
			branch = "└─" if is_last else "├─"
			continuation = "   " if is_last else "│  "
		}

		append(&app.rows, Ui_Row {
			type = .Partition,
			disk_index = disk_index,
			path = part.path,
			disk_path = app.disks[disk_index].path,
			is_swap = is_swap_partition(part),
			is_locked = is_locked_luks(part),
			dev_col = strings.concatenate({prefix, branch, " ", part.path}, allocator),
			name_col = partition_description(part, allocator),
			serial_col = "-",
			mnt_col = partition_mount_description(part, allocator),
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
rebuild_rows :: proc(app: ^App) {
	selected_path, selected_disk_path: string
	if row, ok := selected_row(app); ok {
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
			tag = "[internal]"
		case .System:
			tag = "[system]"
		}

		name_col := disk.name
		if tag != "" {
			name_col = strings.concatenate({tag, " ", disk.name}, allocator)
		}

		mnt_col := "0"
		if total := total_mounted_or_unlocked(disk.state); total > 0 {
			mnt_col = fmt.aprintf(
				"%d (%d mnt, %d crypt)",
				total, disk.mounted_count, disk.crypt_unlocked_count,
				allocator = allocator,
			)
		}

		append(&app.rows, Ui_Row {
			type = .Device,
			disk_index = i,
			path = disk.path,
			disk_path = disk.path,
			dev_col = disk.path,
			name_col = name_col,
			serial_col = disk.serial,
			mnt_col = mnt_col,
			state = disk.state,
		})

		if app.expanded[disk.path] {
			append_partition_rows(app, disk.partitions, i, "")
		}
	}

	// If the selected partition is gone, fall back to its disk
	selected := app.list_model.selected
	index := find_row(app, selected_path, selected_disk_path)
	if index < 0 {
		index = find_row(app, selected_disk_path, selected_disk_path)
	}
	if index >= 0 {
		selected = index
	}
	format_table(app, selected)
}

// ---- Actions ----

@(private = "file")
refresh_disks :: proc(app: ^App, preserve_status := false) -> bool {
	previous_message := strings.clone(strings.to_string(app.status_raw), context.temp_allocator)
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
	sel := app.list_model.selected
	if len(app.rows) == 0 || sel < 0 || sel >= len(app.rows) {
		return {}, false
	}
	return app.rows[sel], true
}

@(private = "file")
move_selection :: proc(app: ^App, delta: int) {
	if len(app.rows) == 0 {
		return
	}
	tui.list_model_set_selected(&app.list_model, app.list_model.selected + delta)
}

@(private = "file")
handle_expand :: proc(app: ^App) {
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

// Finds the disk matching the saved identity (path, name, serial)
@(private = "file")
find_matching_disk :: proc(app: ^App, disk_path, disk_name, serial: string) -> (disk: Disk_Info, ok: bool) {
	for candidate in app.disks {
		if candidate.path == disk_path {
			same := candidate.name == disk_name && candidate.serial == serial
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

// Modal dialog prompting for one LUKS passphrase. Returns true if submitted (non-empty).
@(private = "file")
ask_passphrase :: proc(
	app: ^App,
	target: string,
	index, total: int,
	pass_model: ^tui.Text_Model,
) -> bool {
	tui.text_model_wipe(pass_model)

	prompt_text :=
		fmt.tprintf("Passphrase for %s (%d of %d):", target, index + 1, total) \
		if total > 1 else fmt.tprintf("Passphrase for %s:", target)

	lbl := tui.new_label(prompt_text)
	lbl.plain = true

	input := tui.new_text_input(pass_model)
	input.password = true
	input.pref_width = 44
	input.max_length = PASSPHRASE_CAPACITY

	body := tui.vbox(1)
	tui.add(body, lbl)
	tui.add(body, input)

	dlg := tui.new_dialog("Unlock LUKS", body)
	defer tui.widget_destroy(dlg)

	cancel_label := "~S~kip" if total > 1 else "~C~ancel"
	tui.dialog_add_button(dlg, "~U~nlock", tui.ID_OK, make_default = true, closes = false)
	tui.dialog_add_button(dlg, cancel_label, tui.ID_CANCEL)

	if !tui.app_show(&app.tui_app, dlg) {
		return false
	}
	tui.app_focus(&app.tui_app, input)

	for !dlg.done {
		ev, alive := tui.app_poll(&app.tui_app)
		if !alive {
			tui.app_abort_modal(&app.tui_app, dlg)
			return false
		}
		if ev.kind == .Activated && ev.id == tui.ID_OK {
			if len(pass_model.text) > 0 {
				tui.app_close_dialog(&app.tui_app, tui.ID_OK)
			}
		}
	}
	return dlg.result == tui.ID_OK
}

// Prompts for passphrases and unlocks one or more locked LUKS containers on `disk`.
@(private = "file")
unlock_containers :: proc(app: ^App, disk: Disk_Info, containers: []string, mount_after: bool) {
	disk_path := strings.clone(disk.path)
	disk_name := strings.clone(disk.name)
	serial := strings.clone(disk.serial)
	defer {
		delete(disk_path)
		delete(disk_name)
		delete(serial)
	}

	queue := make([dynamic]string, 0, len(containers))
	defer {
		for path in queue {
			delete(path)
		}
		delete(queue)
	}
	for path in containers {
		append(&queue, strings.clone(path))
	}

	pass_model: tui.Text_Model
	tui.text_model_init(&pass_model)
	defer {
		tui.text_model_wipe(&pass_model)
		tui.text_model_destroy(&pass_model)
	}

	total := len(queue)
	asked := 0
	for len(queue) > 0 && !tui.app_quit_requested(&app.tui_app) {
		target := strings.clone(queue[0], context.temp_allocator)
		remaining := len(queue)

		submitted := ask_passphrase(app, target, asked, total, &pass_model)
		asked += 1
		if tui.app_quit_requested(&app.tui_app) {
			return
		}
		if !submitted {
			set_status(app, .Success, fmt.tprintf("Skipped unlocking %s.", target))
			delete(queue[0])
			ordered_remove(&queue, 0)
			if remaining > 1 {
				tui.app_draw(&app.tui_app)
			}
			continue
		}

		// Re-verify the disk and container before running udisksctl unlock
		if !refresh_disks(app) {
			tui.text_model_wipe(&pass_model)
			return
		}
		fresh_disk, same := find_matching_disk(app, disk_path, disk_name, serial)
		if !same || !is_still_locked(fresh_disk, target) {
			tui.text_model_wipe(&pass_model)
			set_status(app, .Error, fmt.tprintf("%s has changed or is gone, nothing was done.", target))
			return
		}

		result := unlock_device(target, transmute([]byte)pass_model.text, busy_handler(app))
		tui.text_model_wipe(&pass_model)
		set_result_status(app, result)
		if !refresh_disks(app, preserve_status = true) || !result.success {
			_ = tui.app_drain_input(&app.tui_app)
			return
		}

		if mount_after {
			mounted_disk, still_there := find_matching_disk(app, disk_path, disk_name, serial)
			if !still_there {
				set_status(app, .Error, fmt.tprintf("%s has changed or is gone, nothing was mounted.", target))
				_ = tui.app_drain_input(&app.tui_app)
				return
			}
			// A container directly on a disk has no partition entry, but its content does
			mounted: Operation_Result
			if mounted_disk.path == target {
				mounted = mount_disk_partitions(mounted_disk, busy_handler(app))
			} else {
				part, found := find_partition(mounted_disk.partitions, target)
				if !found {
					_ = tui.app_drain_input(&app.tui_app)
					return
				}
				mounted = mount_partition_tree(part, busy_handler(app))
			}
			set_result_status(app, mounted)
			if !refresh_disks(app, preserve_status = true) || !mounted.success {
				_ = tui.app_drain_input(&app.tui_app)
				return
			}
		}

		_ = tui.app_drain_input(&app.tui_app)

		// Advance queue and drop containers unlocked or removed in the meantime
		delete(queue[0])
		ordered_remove(&queue, 0)
		if current_disk, ok := find_matching_disk(app, disk_path, disk_name, serial); ok {
			for len(queue) > 0 && !is_still_locked(current_disk, queue[0]) {
				delete(queue[0])
				ordered_remove(&queue, 0)
			}
		}
	}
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
		_ = tui.app_drain_input(&app.tui_app)
		return
	}
	_ = tui.app_drain_input(&app.tui_app)

	if fresh, ok := find_matching_disk(app, path, name, serial); ok {
		locked := make([dynamic]string, context.temp_allocator)
		collect_locked_for_disk(fresh, &locked)
		if len(locked) > 0 {
			unlock_containers(app, fresh, locked[:], mount_after = true)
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
			unlock_containers(app, disk, {row.path}, mount_after = false)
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
	_ = tui.app_drain_input(&app.tui_app)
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
	_ = tui.app_drain_input(&app.tui_app)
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
	_ = tui.app_drain_input(&app.tui_app)
}

@(private = "file")
apply_theme_index :: proc(app: ^App, idx: int) {
	if idx < 0 || idx >= len(tui.BUILTIN_THEMES) {
		return
	}
	app.active_theme = idx
	for i in 0 ..< len(tui.BUILTIN_THEMES) {
		tui.bool_model_set(&app.theme_checks[i], i == idx)
	}
	themes := tui.BUILTIN_THEMES
	chosen := themes[idx]()
	tui.app_set_theme(&app.tui_app, chosen)
	if app.config_dir != "" {
		if !save_config(app.config_dir, Config{theme = chosen.name}) {
			log_error(
				fmt.tprintf(
					"Failed to save theme preference to %s/%s.",
					app.config_dir,
					CONFIG_FILE_NAME,
				),
			)
		}
	}
	apply_styles(app)
	rebuild_rows(app)
}

// ---- Event dispatch ----

@(private = "file")
handle_command :: proc(app: ^App, cmd: int) -> (keep_running: bool) {
	switch cmd {
	case CMD_EXPAND:
		handle_expand(app)
	case CMD_MOUNT:
		handle_mount(app)
	case CMD_UNMOUNT:
		handle_unmount(app)
	case CMD_POWER_OFF:
		handle_power_off(app)
	case CMD_REFRESH:
		refresh_disks(app)
		_ = tui.app_drain_input(&app.tui_app)
	case CMD_QUIT:
		return false
	case CMD_HELP:
		tui.app_message_box(&app.tui_app, "Keybindings", HELP_TEXT)
	case CMD_ABOUT:
		about := fmt.tprintf(
			"Removable Disks Manager (diskpoff-tui)\nVersion: %s\n\nLicense: GPLv3",
			VERSION,
		)
		tui.app_message_box(&app.tui_app, "About", about)
	case:
		if cmd >= CMD_THEME_BASE && cmd < CMD_THEME_BASE + len(tui.BUILTIN_THEMES) {
			apply_theme_index(app, cmd - CMD_THEME_BASE)
		}
	}
	return true
}

// Processes a single polled ovisiotui event. Returns false when the app should quit.
app_handle_event :: proc(app: ^App, ev: tui.Event) -> (keep_running: bool) {
	#partial switch ev.kind {
	case .Resize:
		tui.app_draw(&app.tui_app)
		sync_table_layout(app)
		return true
	case .Activated:
		return handle_command(app, ev.id)
	case .Key:
		if ev.handled || ev.key.mods & {.Ctrl, .Alt} != {} {
			return true
		}
		#partial switch ev.key.key {
		case .Escape:
			return false
		case .F1:
			return handle_command(app, CMD_HELP)
		case .Character:
			switch ev.key.ch {
			case 'q', 'Q':
				return false
			case 'j', 'J':
				move_selection(app, 1)
			case 'k', 'K':
				move_selection(app, -1)
			case 'm', 'M':
				return handle_command(app, CMD_MOUNT)
			case 'u', 'U':
				return handle_command(app, CMD_UNMOUNT)
			case 'p', 'P':
				return handle_command(app, CMD_POWER_OFF)
			case 'r', 'R':
				return handle_command(app, CMD_REFRESH)
			}
		}
	}
	return true
}

app_run :: proc(app: ^App) {
	set_status(app, .Success, "Ready.")
	tui.app_draw(&app.tui_app)
	sync_table_layout(app)
	refresh_disks(app)
	sync_table_layout(app)

	for ev in tui.app_poll(&app.tui_app) {
		free_all(context.temp_allocator)
		if !app_handle_event(app, ev) {
			return
		}
		sync_table_layout(app)
	}
}
