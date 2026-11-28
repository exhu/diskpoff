// Device model: parsing of `lsblk -J` and `findmnt -J` output and collection of
// mount/crypt state.
package main

import "core:encoding/json"
import "core:fmt"
import "core:slice"
import "core:strings"
import "core:sys/posix"
import "core:unicode/utf8"

SWAP_MOUNTPOINT :: "[SWAP]"

// A filesystem mounted at one of these marks its disk as the system disk
@(private = "file")
SYSTEM_MOUNTPOINTS := [?]string{"/", "/boot", "/boot/efi", "/efi", "/home", "/usr", "/var"}

// Why a disk must not be unmounted or powered off
Protection :: enum {
	None,
	Internal, // built into the machine
	System, // the running system lives on it, even if it is an external disk
}

// State of a block device node together with everything below it.
Subtree_State :: struct {
	mounted_count:        int, // mounted filesystems, swap excluded
	crypt_unlocked_count: int, // unlocked LUKS containers
	mount_paths:          [dynamic]string, // paths to unmount (depth-first: leaves first)
	// Those of mount_paths that must stay mounted if the disk is protected
	fixed_mount_paths:    [dynamic]string,
	crypt_lock_paths:     [dynamic]string, // paths to lock
	swap_paths:           [dynamic]string, // active swap devices
}

Partition_Info :: struct {
	path:        string,
	size:        string,
	type:        string,
	fstype:      string,
	label:       string,
	mountpoints: []string,
	children:    []Partition_Info,
	using state: Subtree_State,
}

Disk_Info :: struct {
	path:        string, // e.g. /dev/sdb
	name:        string, // e.g. Samsung T7 or sdb
	serial:      string, // e.g. 25074E933396 or "-"
	fstype:      string, // set when a filesystem sits directly on the disk
	protection:  Protection,
	partitions:  []Partition_Info,
	using state: Subtree_State,
}

// A line of /etc/fstab that lets ordinary users mount the filesystem
Fstab_Entry :: struct {
	source: string, // device path
	target: string, // mount point
}

Parsed_Node :: struct {
	name, path, model, vendor, serial, size, type, fstype, label: string,
	tran:                                                        string, // transport: usb, nvme, sata, ...
	hotplug, rm:                                                 bool,
	mountpoints:                                                 []string,
	children:                                                    []Parsed_Node,
}

total_mounted_or_unlocked :: proc(state: Subtree_State) -> int {
	return state.mounted_count + state.crypt_unlocked_count
}

// Replaces control characters, so that strings coming from outside (volume labels,
// command output) cannot inject terminal escape sequences.
sanitize :: proc(s: string, allocator := context.allocator) -> string {
	b := strings.builder_make(0, len(s), allocator)
	for r in s {
		is_control := r < 0x20 || (r >= 0x7f && r <= 0x9f)
		strings.write_rune(&b, ' ' if is_control else r)
	}
	return strings.to_string(b)
}

@(private = "file")
clean_string :: proc(s: string) -> string {
	return sanitize(strings.trim_space(s))
}

@(private = "file")
json_string :: proc(obj: json.Object, key: string) -> string {
	#partial switch v in obj[key] {
	case json.String:
		return clean_string(v)
	case json.Integer:
		return fmt.aprint(v)
	case json.Boolean:
		return "true" if v else "false"
	}
	return ""
}

// Older versions of lsblk print flags as "1"/"0" instead of true/false
@(private = "file")
json_flag :: proc(obj: json.Object, key: string) -> bool {
	value := json_string(obj, key)
	return value == "true" || value == "1"
}

@(private = "file")
append_unique :: proc(list: ^[dynamic]string, value: string) {
	if value != "" && !slice.contains(list[:], value) {
		append(list, value)
	}
}

@(private = "file")
json_mountpoints :: proc(obj: json.Object) -> []string {
	result: [dynamic]string

	if list, ok := obj["mountpoints"].(json.Array); ok {
		for value in list {
			if s, is_string := value.(json.String); is_string {
				append_unique(&result, clean_string(s))
			}
		}
	}
	if s, ok := obj["mountpoint"].(json.String); ok {
		append_unique(&result, clean_string(s))
	}
	return result[:]
}

@(private = "file")
parse_node :: proc(obj: json.Object) -> (node: Parsed_Node) {
	node.name = json_string(obj, "name")
	node.path = json_string(obj, "path")
	if node.path == "" && node.name != "" {
		node.path = strings.concatenate({"/dev/", node.name})
	}
	node.model = json_string(obj, "model")
	node.vendor = json_string(obj, "vendor")
	node.serial = json_string(obj, "serial")
	node.size = json_string(obj, "size")
	node.type = json_string(obj, "type")
	node.fstype = json_string(obj, "fstype")
	node.label = json_string(obj, "label")
	node.tran = json_string(obj, "tran")
	node.hotplug = json_flag(obj, "hotplug")
	node.rm = json_flag(obj, "rm")
	node.mountpoints = json_mountpoints(obj)

	if list, ok := obj["children"].(json.Array); ok {
		children: [dynamic]Parsed_Node
		for value in list {
			if child, is_object := value.(json.Object); is_object {
				append(&children, parse_node(child))
			}
		}
		node.children = children[:]
	}
	return
}

// The last of these options wins, as in mount(8). Others such as "user=name" do not count.
@(private = "file")
is_user_mountable :: proc(options: string) -> (result: bool) {
	rest := options
	for option in strings.split_iterator(&rest, ",") {
		switch option {
		case "user", "users":
			result = true
		case "nouser":
			result = false
		}
	}
	return
}

// True if both name the same device, possibly through symlinks like /dev/disk/by-id/...
@(private = "file")
is_same_device :: proc(a, b: string) -> bool {
	if a == b {
		return true
	}
	// Relative names like "tmpfs" must not be resolved against the working directory
	if !strings.has_prefix(a, "/") || !strings.has_prefix(b, "/") {
		return false
	}
	buffer_a, buffer_b: [posix.PATH_MAX]byte
	real_a := posix.realpath(strings.clone_to_cstring(a, context.temp_allocator), raw_data(buffer_a[:]))
	real_b := posix.realpath(strings.clone_to_cstring(b, context.temp_allocator), raw_data(buffer_b[:]))
	return real_a != nil && real_b != nil && real_a == real_b
}

// Whether a mounted node may be unmounted even on a protected disk. Every place it is
// mounted at must be listed in fstab for it, and none may be a system mount point.
@(private = "file")
is_user_unmountable :: proc(node: Parsed_Node, entries: []Fstab_Entry) -> bool {
	next_mountpoint: for mountpoint in node.mountpoints {
		if mountpoint == SWAP_MOUNTPOINT || mountpoint == "null" {
			continue
		}
		if slice.contains(SYSTEM_MOUNTPOINTS[:], mountpoint) {
			return false
		}
		for entry in entries {
			if entry.target == mountpoint && is_same_device(entry.source, node.path) {
				continue next_mountpoint
			}
		}
		return false
	}
	return true
}

@(private = "file")
collect_state :: proc(node: Parsed_Node, entries: []Fstab_Entry, state: ^Subtree_State) {
	// Process children first (depth-first)
	swap_count_before := len(state.swap_paths)
	for child in node.children {
		collect_state(child, entries, state)
	}

	is_mounted, is_swap: bool
	for mountpoint in node.mountpoints {
		switch mountpoint {
		case SWAP_MOUNTPOINT:
			is_swap = true
		case "null":
		case:
			is_mounted = true
		}
	}
	if is_mounted {
		state.mounted_count += 1
		append_unique(&state.mount_paths, node.path)
		if !is_user_unmountable(node, entries) {
			append_unique(&state.fixed_mount_paths, node.path)
		}
	}
	if is_swap {
		append_unique(&state.swap_paths, node.path)
	}

	// A LUKS container with children is unlocked
	if node.fstype == "crypto_LUKS" && len(node.children) > 0 {
		state.crypt_unlocked_count += 1
		// Locking it would pull the device from under active swap, so leave it unlocked
		if len(state.swap_paths) == swap_count_before {
			append_unique(&state.crypt_lock_paths, node.path)
		}
	}
}

@(private = "file")
has_system_mountpoint :: proc(node: Parsed_Node) -> bool {
	for mountpoint in node.mountpoints {
		if slice.contains(SYSTEM_MOUNTPOINTS[:], mountpoint) {
			return true
		}
	}
	for child in node.children {
		if has_system_mountpoint(child) {
			return true
		}
	}
	return false
}

// A disk counts as external if it is hotplug, removable or on USB. Not every external
// disk sets all of these. If lsblk reports none of them, the disk stays protected.
@(private = "file")
disk_protection :: proc(node: Parsed_Node) -> Protection {
	switch {
	case has_system_mountpoint(node):
		return .System
	case node.hotplug || node.rm || node.tran == "usb":
		return .None
	}
	return .Internal
}

@(private = "file")
partitions_from_nodes :: proc(nodes: []Parsed_Node, entries: []Fstab_Entry) -> []Partition_Info {
	result := make([]Partition_Info, len(nodes))
	for node, i in nodes {
		part := &result[i]
		part.path = node.path
		part.size = node.size
		part.type = node.type
		part.fstype = node.fstype
		part.label = node.label
		part.mountpoints = node.mountpoints
		collect_state(node, entries, &part.state)
		part.children = partitions_from_nodes(node.children, entries)
	}
	return result
}

@(private = "file")
disk_from_node :: proc(node: Parsed_Node, entries: []Fstab_Entry) -> (disk: Disk_Info) {
	disk.path = node.path
	disk.serial = node.serial if node.serial != "" else "-"
	disk.fstype = node.fstype
	disk.protection = disk_protection(node)

	// Construct friendly name/model
	switch {
	case node.vendor != "" && node.model != "":
		if strings.contains(node.model, node.vendor) {
			disk.name = node.model
		} else {
			disk.name = strings.concatenate({node.vendor, " ", node.model})
		}
	case node.model != "":
		disk.name = node.model
	case node.vendor != "":
		disk.name = node.vendor
	case:
		disk.name = node.name
	}

	collect_state(node, entries, &disk.state)
	disk.partitions = partitions_from_nodes(node.children, entries)
	return
}

// Parses the output of `lsblk -J`. Everything reachable from the result is allocated
// with `allocator`, which is expected to be an arena: nothing is freed individually.
// The intermediate JSON tree goes to the temporary allocator.
parse_lsblk_json :: proc(
	text: string,
	allocator := context.allocator,
	entries: []Fstab_Entry = nil,
) -> (
	disks: []Disk_Info,
	ok: bool,
) {
	if !utf8.valid_string(text) {
		return nil, false
	}
	root_value, err := json.parse_string(text, parse_integers = true, allocator = context.temp_allocator)
	if err != .None {
		return nil, false
	}
	root := root_value.(json.Object) or_return
	devices := root["blockdevices"].(json.Array) or_return

	context.allocator = allocator
	result: [dynamic]Disk_Info
	for value in devices {
		obj, is_object := value.(json.Object)
		if !is_object {
			continue
		}
		node := parse_node(obj)
		if node.type == "disk" {
			append(&result, disk_from_node(node, entries))
		}
	}
	return result[:], true
}

// Parses the output of `findmnt --fstab --evaluate -J`, keeping only the entries that
// users may mount. A device that is not present has a null source and is skipped.
parse_findmnt_json :: proc(text: string, allocator := context.allocator) -> (entries: []Fstab_Entry, ok: bool) {
	if !utf8.valid_string(text) {
		return nil, false
	}
	root_value, err := json.parse_string(text, parse_integers = true, allocator = context.temp_allocator)
	if err != .None {
		return nil, false
	}
	root := root_value.(json.Object) or_return
	filesystems := root["filesystems"].(json.Array) or_return

	context.allocator = allocator
	result: [dynamic]Fstab_Entry
	for value in filesystems {
		obj, is_object := value.(json.Object)
		if !is_object || !is_user_mountable(json_string(obj, "options")) {
			continue
		}
		entry := Fstab_Entry{json_string(obj, "source"), json_string(obj, "target")}
		if entry.source != "" && entry.target != "" {
			append(&result, entry)
		}
	}
	return result[:], true
}

// True for swap partitions, whether the swap is active or not
is_swap_partition :: proc(part: Partition_Info) -> bool {
	return part.fstype == "swap" || part.type == "swap" || slice.contains(part.mountpoints, SWAP_MOUNTPOINT)
}

@(private = "file")
is_partition_mounted :: proc(part: Partition_Info) -> bool {
	for mountpoint in part.mountpoints {
		if mountpoint != "null" && mountpoint != SWAP_MOUNTPOINT {
			return true
		}
	}
	return false
}

collect_mountable_from_tree :: proc(part: Partition_Info, candidates, already_mounted: ^[dynamic]string) {
	if is_swap_partition(part) {
		return
	}

	// With children (decrypted LUKS container or LVM volume), recurse into them
	if len(part.children) > 0 {
		for child in part.children {
			collect_mountable_from_tree(child, candidates, already_mounted)
		}
		return
	}

	// Locked LUKS containers cannot be mounted without unlocking. An LVM physical volume
	// without children has no active logical volumes.
	if part.fstype == "crypto_LUKS" || part.fstype == "LVM2_member" {
		return
	}

	append_unique(already_mounted if is_partition_mounted(part) else candidates, part.path)
}

collect_mountable_for_disk :: proc(disk: Disk_Info, candidates, already_mounted: ^[dynamic]string) {
	if len(disk.partitions) == 0 {
		switch {
		case disk.path == "":
		case disk.mounted_count > 0:
			append(already_mounted, disk.path)
		case len(disk.swap_paths) > 0 || disk.fstype == "swap" || disk.fstype == "crypto_LUKS":
		// Nothing that can be mounted directly on the disk
		case:
			append(candidates, disk.path)
		}
		return
	}

	for part in disk.partitions {
		collect_mountable_from_tree(part, candidates, already_mounted)
	}
}

is_locked_luks :: proc(part: Partition_Info) -> bool {
	return part.fstype == "crypto_LUKS" && len(part.children) == 0
}

@(private = "file")
collect_locked_from_tree :: proc(part: Partition_Info, locked: ^[dynamic]string) {
	if is_locked_luks(part) {
		append_unique(locked, part.path)
	}
	for child in part.children {
		collect_locked_from_tree(child, locked)
	}
}

// The locked LUKS containers of a disk
collect_locked_for_disk :: proc(disk: Disk_Info, locked: ^[dynamic]string) {
	// Without partitions, the container is directly on the disk
	if len(disk.partitions) == 0 {
		if disk.fstype == "crypto_LUKS" {
			append_unique(locked, disk.path)
		}
		return
	}
	for part in disk.partitions {
		collect_locked_from_tree(part, locked)
	}
}

// Searches the whole tree for the partition with this path
find_partition :: proc(parts: []Partition_Info, path: string) -> (found: Partition_Info, ok: bool) {
	for part in parts {
		if part.path == path {
			return part, true
		}
		if found, ok = find_partition(part.children, path); ok {
			return
		}
	}
	return {}, false
}
