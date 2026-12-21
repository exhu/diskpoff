// Running of lsblk/findmnt/udisksctl and the disk operations built on top of them.
package main

import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:time"

BUSY_INTERVAL :: 60 * time.Millisecond

Command_Result :: struct {
	exit_code: int,
	output:    string,
	error:     string,
}

// Called periodically while a command runs.
Busy :: struct {
	callback:  proc(data: rawptr, description: string),
	cancelled: proc(data: rawptr) -> bool,
	data:      rawptr,
}

@(private = "file")
is_cancelled :: proc(busy: Busy) -> bool {
	return busy.cancelled != nil && busy.cancelled(busy.data)
}

Operation_Result :: struct {
	success: bool,
	message: string,
}

@(private = "file")
command_failure :: proc(message: string) -> Command_Result {
	return {exit_code = -1, error = message}
}

// Runs a command, capturing stdout and stderr while it runs so that it never blocks
// on a full pipe. A pending quit request kills the command. `input`, if given, becomes
// the command's stdin. It must fit into a pipe buffer.
// The results are allocated with the temporary allocator.
run_command :: proc(
	command: []string,
	description: string,
	busy: Busy = {},
	input: []byte = nil,
) -> Command_Result {
	if is_cancelled(busy) {
		return command_failure("interrupted")
	}

	stdout_r, stdout_w, stdout_err := os.pipe()
	if stdout_err != nil {
		return command_failure(os.error_string(stdout_err))
	}
	defer os.close(stdout_r)

	stderr_r, stderr_w, stderr_err := os.pipe()
	if stderr_err != nil {
		os.close(stdout_w)
		return command_failure(os.error_string(stderr_err))
	}
	defer os.close(stderr_r)

	stdin_r: ^os.File
	if input != nil {
		r, w, pipe_err := os.pipe()
		if pipe_err != nil {
			os.close(stdout_w)
			os.close(stderr_w)
			return command_failure(os.error_string(pipe_err))
		}
		// Written and closed before the start: the child gets EOF, and cannot inherit
		// the write end
		_, write_err := os.write(w, input)
		os.close(w)
		if write_err != nil {
			os.close(r)
			os.close(stdout_w)
			os.close(stderr_w)
			return command_failure(os.error_string(write_err))
		}
		stdin_r = r
	}

	process, start_err := os.process_start(
		{command = command, stdin = stdin_r, stdout = stdout_w, stderr = stderr_w},
	)
	if stdin_r != nil {
		os.close(stdin_r)
	}
	// Our copies of the write ends must be closed for the read ends to reach EOF
	os.close(stdout_w)
	os.close(stderr_w)
	if start_err != nil {
		return command_failure(fmt.tprintf("cannot run %s: %s", command[0], os.error_string(start_err)))
	}

	files := [2]^os.File{stdout_r, stderr_r}
	buffers: [2][dynamic]byte
	for &buffer in buffers {
		buffer.allocator = context.temp_allocator
	}

	fds: [2]posix.pollfd
	for file, i in files {
		fds[i] = {fd = posix.FD(os.fd(file)), events = {.IN}}
	}

	open_count := len(fds)
	last_tick: time.Tick
	interrupted := false
	chunk: [4096]byte = ---

	for open_count > 0 {
		if is_cancelled(busy) {
			interrupted = true
			_ = os.process_kill(process)
			break
		}

		if busy.callback != nil && time.tick_since(last_tick) >= BUSY_INTERVAL {
			busy.callback(busy.data, description)
			last_tick = time.tick_now()
		}

		timeout_ms := i32(time.duration_milliseconds(BUSY_INTERVAL))
		if posix.poll(raw_data(fds[:]), len(fds), timeout_ms) <= 0 {
			continue // timeout, or interrupted by a signal
		}

		for &p, i in fds {
			if p.fd < 0 || p.revents == {} {
				continue
			}
			n, read_err := os.read(files[i], chunk[:])
			if n > 0 {
				append(&buffers[i], ..chunk[:n])
			}
			if n <= 0 || read_err != nil {
				p.fd = -1 // poll ignores negative descriptors
				open_count -= 1
			}
		}
	}

	state, wait_err := os.process_wait(process)
	switch {
	case interrupted:
		return command_failure("interrupted")
	case wait_err != nil:
		return command_failure(os.error_string(wait_err))
	}

	exit_code := state.exit_code
	if !state.success && exit_code == 0 {
		exit_code = -1
	}
	return {
		exit_code = exit_code,
		output = strings.trim_space(string(buffers[0][:])),
		error = strings.trim_space(string(buffers[1][:])),
	}
}

@(private = "file")
command_error_text :: proc(result: Command_Result) -> string {
	return result.error if result.error != "" else result.output
}

// The fstab entries that users may mount, allocated with the temporary allocator.
// On any failure there are none, so that nothing on a protected disk can be unmounted.
@(private = "file")
fetch_fstab_entries :: proc(busy: Busy) -> []Fstab_Entry {
	command := []string{"findmnt", "--fstab", "--evaluate", "-J", "-o", "SOURCE,TARGET,OPTIONS"}

	result := run_command(command, "Reading fstab (findmnt)...", busy)
	if result.exit_code != 0 {
		// findmnt fails without any output if there is nothing to list
		text := command_error_text(result)
		if text != "" && !is_cancelled(busy) {
			log_error(fmt.tprintf("findmnt error: %s", sanitize(text, context.temp_allocator)))
		}
		return nil
	}

	entries, ok := parse_findmnt_json(result.output, context.temp_allocator)
	if !ok {
		log_error("findmnt error: cannot parse its JSON output")
	}
	return entries
}

// Queries the disks. On success the result is allocated in `arena`.
// A non-empty `error_message` means failure.
fetch_disks :: proc(arena: ^virtual.Arena, busy: Busy = {}) -> (disks: []Disk_Info, error_message: string) {
	entries := fetch_fstab_entries(busy)

	command := []string {
		"lsblk",
		"-J",
		"-o",
		"NAME,PATH,MODEL,SERIAL,HOTPLUG,RM,TRAN,TYPE,MOUNTPOINTS,FSTYPE,UUID,SIZE,VENDOR,LABEL,REV",
	}

	result := run_command(command, "Querying disks (lsblk)...", busy)
	if result.exit_code != 0 {
		text := sanitize(command_error_text(result), context.temp_allocator)
		return nil, fmt.tprintf("lsblk error: %s", text)
	}

	ok: bool
	disks, ok = parse_lsblk_json(result.output, virtual.arena_allocator(arena), entries)
	if !ok {
		return nil, "lsblk error: cannot parse its JSON output"
	}
	return disks, ""
}

@(private = "file")
udisksctl :: proc(action, device_path, gerund: string, busy: Busy) -> Command_Result {
	command := []string{"udisksctl", action, "-b", device_path, "--no-user-interaction"}
	return run_command(command, fmt.tprintf("%s %s...", gerund, device_path), busy)
}

@(private = "file")
mount_device :: proc(device_path: string, busy: Busy) -> Command_Result {
	return udisksctl("mount", device_path, "Mounting", busy)
}

@(private = "file")
unmount_device :: proc(device_path: string, busy: Busy) -> Command_Result {
	return udisksctl("unmount", device_path, "Unmounting", busy)
}

@(private = "file")
lock_device :: proc(device_path: string, busy: Busy) -> Command_Result {
	return udisksctl("lock", device_path, "Locking", busy)
}

@(private = "file")
power_off_device :: proc(device_path: string, busy: Busy) -> Command_Result {
	return udisksctl("power-off", device_path, "Powering off", busy)
}

// The passphrase goes through a pipe, so that it never appears in the arguments or in
// a file. It is taken as it is, so it must not end in a newline.
unlock_device :: proc(device_path: string, passphrase: []byte, busy: Busy = {}) -> Operation_Result {
	command := []string {
		"udisksctl", "unlock", "-b", device_path,
		"--key-file", "/dev/stdin", "--no-user-interaction",
	}
	description := fmt.tprintf("Unlocking %s...", device_path)
	result := run_command(command, description, busy, passphrase)
	if result.exit_code != 0 {
		return operation_failure("unlock", device_path, result)
	}
	if result.output != "" {
		return {true, sanitize(result.output, context.temp_allocator)}
	}
	return {true, fmt.tprintf("Successfully unlocked %s.", device_path)}
}

// Builds a failure message, dropping the redundant "Error ...: " prefix of udisksctl.
format_operation_error :: proc(action, device_path, raw_error: string) -> string {
	err := strings.trim_space(raw_error)
	if err == "" {
		return fmt.tprintf("Failed to %s %s.", action, device_path)
	}

	verb, sep, rest := strings.partition(action, " ")
	gerund := fmt.tprintf("%sing%s%s", verb, sep, rest)

	prefixes := [?]string {
		fmt.tprintf("Error %s %s: ", gerund, device_path),
		fmt.tprintf("Error %s drive: ", gerund),
		fmt.tprintf("Error %s %s: ", action, device_path),
		fmt.tprintf("Error %s: ", gerund),
		fmt.tprintf("Error %s: ", action),
		"Error: ",
	}
	strip_prefix :: proc(text: string, prefixes: []string) -> string {
		for prefix in prefixes {
			if strings.has_prefix(text, prefix) {
				return strings.trim_space(text[len(prefix):])
			}
		}
		return text
	}
	err = strip_prefix(err, prefixes[:])

	// An error from the daemon has the D-Bus error name, and then repeats the prefix.
	// Both would push the reason off the status line.
	if strings.has_prefix(err, "GDBus.Error:") {
		if end := strings.index(err, ": "); end >= 0 {
			err = strip_prefix(err[end + 2:], prefixes[:])
		}
	}

	return fmt.tprintf("Failed to %s %s: %s", action, device_path, sanitize(err, context.temp_allocator))
}

@(private = "file")
operation_failure :: proc(action, device_path: string, result: Command_Result) -> Operation_Result {
	return {false, format_operation_error(action, device_path, command_error_text(result))}
}

mount_single_partition :: proc(device_path: string, busy: Busy = {}) -> Operation_Result {
	result := mount_device(device_path, busy)
	if result.exit_code != 0 {
		return operation_failure("mount", device_path, result)
	}
	if result.output != "" {
		return {true, sanitize(result.output, context.temp_allocator)}
	}
	return {true, fmt.tprintf("Successfully mounted %s.", device_path)}
}

mount_disk_partitions :: proc(disk: Disk_Info, busy: Busy = {}) -> Operation_Result {
	candidates := make([dynamic]string, context.temp_allocator)
	already_mounted := make([dynamic]string, context.temp_allocator)
	collect_mountable_for_disk(disk, &candidates, &already_mounted)
	return mount_candidates(disk.path, candidates[:], len(already_mounted) > 0, busy)
}

// Mounts everything that can be mounted on a partition and below it
mount_partition_tree :: proc(part: Partition_Info, busy: Busy = {}) -> Operation_Result {
	candidates := make([dynamic]string, context.temp_allocator)
	already_mounted := make([dynamic]string, context.temp_allocator)
	collect_mountable_from_tree(part, &candidates, &already_mounted)
	return mount_candidates(part.path, candidates[:], len(already_mounted) > 0, busy)
}

// `target` is a partition path or a disk path
@(private = "file")
mount_candidates :: proc(
	target: string,
	candidates: []string,
	any_mounted: bool,
	busy: Busy,
) -> Operation_Result {
	if len(candidates) == 0 {
		if any_mounted {
			return {true, fmt.tprintf("All partitions on %s are already mounted.", target)}
		}
		return {true, fmt.tprintf("No mountable partitions found on %s.", target)}
	}

	for device_path in candidates {
		result := mount_device(device_path, busy)
		if result.exit_code != 0 {
			return operation_failure("mount", device_path, result)
		}
	}

	list := strings.join(candidates, ", ", context.temp_allocator)
	return {true, fmt.tprintf("Successfully mounted %s.", list)}
}

// Unmounts (leaves first) and then locks. Stops at the first failure.
@(private = "file")
unmount_and_lock :: proc(state: Subtree_State, busy: Busy) -> Operation_Result {
	for path in state.mount_paths {
		result := unmount_device(path, busy)
		if result.exit_code != 0 {
			return operation_failure("unmount", path, result)
		}
	}
	for path in state.crypt_lock_paths {
		result := lock_device(path, busy)
		if result.exit_code != 0 {
			return operation_failure("lock", path, result)
		}
	}
	return {success = true}
}

// The guard for internal and system disks. It is checked by every operation that
// unmounts, locks or powers off, before any command runs.
@(private = "file")
check_protection :: proc(action: string, disk: Disk_Info) -> (refusal: Operation_Result, refused: bool) {
	reason: string
	switch disk.protection {
	case .None:
		return {}, false
	case .Internal:
		reason = "an internal disk"
	case .System:
		reason = "the system disk"
	}
	message := fmt.tprintf("Cannot %s %s: it is %s (protected).", action, disk.path, reason)
	return {false, message}, true
}

// Whether there is anything that may be unmounted or locked. This is not the case if
// all that is left is LUKS containers kept unlocked for active swap.
has_work :: proc(state: Subtree_State) -> bool {
	return len(state.mount_paths) > 0 || len(state.crypt_lock_paths) > 0
}

// `target` is a partition path or a disk path, `done` the message used without swap
@(private = "file")
unmount_target :: proc(target, done: string, state: Subtree_State, busy: Busy) -> Operation_Result {
	swap := strings.join(state.swap_paths[:], ", ", context.temp_allocator)
	if !has_work(state) {
		if len(state.swap_paths) > 0 {
			return {true, fmt.tprintf("Nothing to unmount on %s: active swap on %s is protected.", target, swap)}
		}
		return {true, fmt.tprintf("Nothing is mounted or unlocked on %s.", target)}
	}

	result := unmount_and_lock(state, busy)
	if result.success {
		if len(state.swap_paths) > 0 {
			result.message = fmt.tprintf("Unmounted %s, but kept active swap on %s.", target, swap)
		} else {
			result.message = done
		}
	}
	return result
}

unmount_and_lock_partition :: proc(
	disk: Disk_Info,
	device_path: string,
	state: Subtree_State,
	busy: Busy = {},
) -> Operation_Result {
	done := fmt.tprintf("Successfully unmounted %s.", device_path)
	refusal, refused := check_protection("unmount", disk)
	if !refused {
		return unmount_target(device_path, done, state, busy)
	}

	// On a protected disk, only filesystems that fstab lets users mount can be unmounted
	if len(state.mount_paths) == 0 || len(state.fixed_mount_paths) > 0 {
		return refusal
	}
	// fstab says nothing about locking, so LUKS containers stay unlocked
	filesystems_only := state
	filesystems_only.crypt_lock_paths = {}
	if state.crypt_unlocked_count > 0 {
		done = fmt.tprintf("Successfully unmounted %s, LUKS is left unlocked (protected disk).", device_path)
	}
	return unmount_target(device_path, done, filesystems_only, busy)
}

unmount_and_lock_disk :: proc(disk: Disk_Info, busy: Busy = {}) -> Operation_Result {
	if refusal, refused := check_protection("unmount", disk); refused {
		return refusal
	}
	done := fmt.tprintf("Unmounted and locked all partitions on %s.", disk.path)
	return unmount_target(disk.path, done, disk.state, busy)
}

power_off_disk :: proc(disk: Disk_Info, busy: Busy = {}) -> Operation_Result {
	if refusal, refused := check_protection("power off", disk); refused {
		return refusal
	}

	// Checked before touching anything, so that the disk is not left half torn down
	if len(disk.swap_paths) > 0 {
		list := strings.join(disk.swap_paths[:], ", ", context.temp_allocator)
		message := fmt.tprintf("Cannot power off %s: swap is active on %s (run swapoff first).", disk.path, list)
		return {false, message}
	}

	// First unmount and lock if anything is mounted or unlocked. An idle disk goes
	// straight to power-off.
	if has_work(disk.state) {
		result := unmount_and_lock_disk(disk, busy)
		if !result.success {
			return result
		}
	}

	result := power_off_device(disk.path, busy)
	if result.exit_code != 0 {
		return operation_failure("power off", disk.path, result)
	}
	return {true, fmt.tprintf("Successfully powered off %s.", disk.path)}
}
