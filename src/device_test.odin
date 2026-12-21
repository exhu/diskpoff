package main

import tui "shared:ovisiotui"
import "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"

SAMPLE_JSON :: `{"blockdevices": [
	{"name": "sdb", "path": "/dev/sdb", "model": "Ultra USB 3.0", "serial": "AA010928374",
	 "hotplug": true, "rm": true, "type": "disk", "mountpoints": [null], "size": "28.8G",
	 "vendor": "SanDisk", "children": [
		{"name": "sdb1", "path": "/dev/sdb1", "type": "part", "mountpoints": ["/media/user/SANDISK"],
		 "fstype": "vfat", "size": "28.8G", "label": "SANDISK"}
	]},
	{"name": "sdc", "path": "/dev/sdc", "model": "Portable SSD", "serial": "1122334455",
	 "tran": "usb", "type": "disk", "mountpoints": [null], "size": "500G", "vendor": "Samsung", "children": [
		{"name": "sdc1", "path": "/dev/sdc1", "type": "part", "fstype": "crypto_LUKS",
		 "mountpoints": [null], "size": "500G", "children": [
			{"name": "luks-backup", "path": "/dev/mapper/luks-backup", "type": "crypt",
			 "mountpoints": ["/mnt/backup"], "fstype": "ext4", "size": "500G", "label": "BACKUP"}
		]}
	]}
]}`

// LVM over LUKS, with an active swap volume; plus a bare disk
COMPLEX_JSON :: `{"blockdevices": [
	{"name": "nvme0n1", "path": "/dev/nvme0n1", "model": "CT2000P310SSD8", "serial": "25074E933396",
	 "type": "disk", "mountpoints": [null], "children": [
		{"name": "nvme0n1p1", "path": "/dev/nvme0n1p1", "type": "part", "mountpoints": ["/boot"]},
		{"name": "nvme0n1p2", "path": "/dev/nvme0n1p2", "type": "part", "fstype": "crypto_LUKS",
		 "mountpoints": [null], "children": [
			{"name": "crypt_root", "path": "/dev/mapper/crypt_root", "type": "crypt",
			 "mountpoints": [null], "children": [
				{"name": "vg-root", "path": "/dev/mapper/vg-root", "type": "lvm", "mountpoints": ["/", "/home"]},
				{"name": "vg-swap", "path": "/dev/mapper/vg-swap", "type": "lvm", "mountpoints": ["[SWAP]"]}
			]}
		]}
	]},
	{"name": "sdd", "path": "/dev/sdd", "model": null, "vendor": null, "serial": null,
	 "type": "disk", "mountpoints": [null], "children": []},
	{"name": "sr0", "path": "/dev/sr0", "type": "rom", "mountpoints": [null]}
]}`

SWAP_JSON :: `{"blockdevices": [
	{"name": "sde", "path": "/dev/sde", "type": "disk", "mountpoints": [null], "children": [
		{"name": "sde1", "path": "/dev/sde1", "type": "part", "fstype": "ext4", "mountpoints": [null]},
		{"name": "sde2", "path": "/dev/sde2", "type": "part", "fstype": "swap", "mountpoints": [null]},
		{"name": "sde3", "path": "/dev/sde3", "type": "part", "fstype": "vfat", "mountpoints": [null]}
	]},
	{"name": "sdf", "path": "/dev/sdf", "type": "disk", "mountpoints": [null], "children": [
		{"name": "sdf1", "path": "/dev/sdf1", "type": "part", "fstype": "swap", "mountpoints": [null]}
	]}
]}`

// Filesystems placed directly on the disk
WHOLE_DISK_JSON :: `{"blockdevices": [
	{"name": "sda", "type": "disk", "fstype": "swap", "mountpoints": [null]},
	{"name": "sdb", "type": "disk", "fstype": "swap", "mountpoints": ["[SWAP]"]},
	{"name": "sdc", "type": "disk", "fstype": "crypto_LUKS", "mountpoints": [null]},
	{"name": "sdd", "type": "disk", "fstype": "ext4", "mountpoints": [null]}
]}`

// Disks for the tests that call operations. The paths do not exist, so that a broken
// guard cannot touch a real disk.
PROTECTION_JSON :: `{"blockdevices": [
	{"name": "test-system", "path": "/dev/test-system", "tran": "usb", "hotplug": true, "rm": true,
	 "type": "disk", "children": [
		{"path": "/dev/test-system1", "type": "part", "fstype": "ext4", "mountpoints": ["/"]}
	]},
	{"name": "test-internal", "path": "/dev/test-internal", "tran": "sata", "hotplug": false, "rm": false,
	 "type": "disk", "children": [
		{"path": "/dev/test-internal1", "type": "part", "fstype": "ext4", "mountpoints": ["/mnt/data"]}
	]},
	{"name": "test-unknown", "path": "/dev/test-unknown", "type": "disk"},
	{"name": "test-usb", "path": "/dev/test-usb", "tran": "usb", "hotplug": false, "rm": false, "type": "disk"},
	{"name": "test-flags", "path": "/dev/test-flags", "hotplug": "1", "rm": "0", "type": "disk"},
	{"name": "test-card", "path": "/dev/test-card", "rm": true, "type": "disk"},
	{"name": "test-swap", "path": "/dev/test-swap", "hotplug": true, "type": "disk", "children": [
		{"path": "/dev/test-swap1", "type": "part", "fstype": "swap", "mountpoints": ["[SWAP]"]}
	]},
	{"name": "test-luks", "path": "/dev/test-luks", "hotplug": true, "type": "disk", "children": [
		{"path": "/dev/test-luks1", "type": "part", "fstype": "crypto_LUKS", "children": [
			{"path": "/dev/mapper/test-swap", "type": "crypt", "fstype": "swap", "mountpoints": ["[SWAP]"]}
		]}
	]}
]}`

@(private = "file")
parse :: proc(t: ^testing.T, arena: ^virtual.Arena, text: string) -> []Disk_Info {
	disks, ok := parse_lsblk_json(text, virtual.arena_allocator(arena))
	testing.expect(t, ok)
	return disks
}

@(private = "file")
expect_paths :: proc(t: ^testing.T, actual: []string, expected: []string, loc := #caller_location) {
	testing.expectf(t, slice.equal(actual, expected), "expected %v, got %v", expected, actual, loc = loc)
}

@(test)
test_parse_disks :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	disks := parse(t, &arena, SAMPLE_JSON)
	testing.expect_value(t, len(disks), 2)

	sdb := disks[0]
	testing.expect_value(t, sdb.path, "/dev/sdb")
	testing.expect_value(t, sdb.name, "SanDisk Ultra USB 3.0")
	testing.expect_value(t, sdb.serial, "AA010928374")
	testing.expect_value(t, sdb.mounted_count, 1)
	testing.expect_value(t, sdb.crypt_unlocked_count, 0)
	expect_paths(t, sdb.mount_paths[:], {"/dev/sdb1"})
	testing.expect_value(t, len(sdb.partitions), 1)
	testing.expect_value(t, sdb.partitions[0].fstype, "vfat")
	testing.expect_value(t, sdb.partitions[0].label, "SANDISK")
	expect_paths(t, sdb.partitions[0].mountpoints, {"/media/user/SANDISK"})
	expect_paths(t, sdb.partitions[0].mount_paths[:], {"/dev/sdb1"})

	sdc := disks[1]
	testing.expect_value(t, sdc.name, "Samsung Portable SSD")
	testing.expect_value(t, sdc.mounted_count, 1)
	testing.expect_value(t, sdc.crypt_unlocked_count, 1)
	testing.expect_value(t, total_mounted_or_unlocked(sdc.state), 2)
	expect_paths(t, sdc.mount_paths[:], {"/dev/mapper/luks-backup"})
	expect_paths(t, sdc.crypt_lock_paths[:], {"/dev/sdc1"})

	sdc1 := sdc.partitions[0]
	expect_paths(t, sdc1.mount_paths[:], {"/dev/mapper/luks-backup"})
	expect_paths(t, sdc1.crypt_lock_paths[:], {"/dev/sdc1"})
	testing.expect_value(t, len(sdc1.children), 1)

	luks := sdc1.children[0]
	testing.expect_value(t, luks.path, "/dev/mapper/luks-backup")
	testing.expect_value(t, luks.label, "BACKUP")
	expect_paths(t, luks.mount_paths[:], {"/dev/mapper/luks-backup"})
	testing.expect_value(t, len(luks.crypt_lock_paths), 0)
}

@(test)
test_swap_is_not_mounted :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	disks := parse(t, &arena, COMPLEX_JSON)
	testing.expect_value(t, len(disks), 2) // the rom device is skipped

	nvme := disks[0]
	testing.expect_value(t, nvme.name, "CT2000P310SSD8")
	testing.expect_value(t, nvme.mounted_count, 2)
	testing.expect_value(t, nvme.crypt_unlocked_count, 1)
	testing.expect_value(t, total_mounted_or_unlocked(nvme.state), 3)
	expect_paths(t, nvme.mount_paths[:], {"/dev/nvme0n1p1", "/dev/mapper/vg-root"})
	expect_paths(t, nvme.swap_paths[:], {"/dev/mapper/vg-swap"})
	expect_paths(t, nvme.partitions[1].mount_paths[:], {"/dev/mapper/vg-root"})
	// The container holding the active swap must not be locked
	expect_paths(t, nvme.partitions[1].crypt_lock_paths[:], {})

	sdd := disks[1]
	testing.expect_value(t, sdd.name, "sdd")
	testing.expect_value(t, sdd.serial, "-")
	testing.expect_value(t, total_mounted_or_unlocked(sdd.state), 0)
	testing.expect_value(t, len(sdd.partitions), 0)
}

@(test)
test_protection :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	disks := parse(t, &arena, PROTECTION_JSON)

	expected := [?]Protection{.System, .Internal, .Internal, .None, .None, .None, .None, .None}
	testing.expect_value(t, len(disks), len(expected))
	for disk, i in disks {
		testing.expectf(t, disk.protection == expected[i], "%s: got %v", disk.path, disk.protection)
	}

	// The system is found below LUKS and LVM too
	complex := parse(t, &arena, COMPLEX_JSON)
	testing.expect_value(t, complex[0].protection, Protection.System)
}

@(test)
test_protected_disks_are_refused :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	disks := parse(t, &arena, PROTECTION_JSON)
	system, internal := disks[0], disks[1]

	testing.expect_value(
		t,
		power_off_disk(system).message,
		"Cannot power off /dev/test-system: it is the system disk (protected).",
	)
	testing.expect_value(
		t,
		unmount_and_lock_disk(internal).message,
		"Cannot unmount /dev/test-internal: it is an internal disk (protected).",
	)
	for disk in ([]Disk_Info{system, internal}) {
		part := disk.partitions[0]
		testing.expect(t, !power_off_disk(disk).success)
		testing.expect(t, !unmount_and_lock_disk(disk).success)
		testing.expect(t, !unmount_and_lock_partition(disk, part.path, part.state).success)
	}
}

// Mounted filesystems on an internal disk. The paths do not exist, see above.
USER_JSON :: `{"blockdevices": [
	{"name": "test-int", "path": "/dev/test-int", "tran": "sata", "type": "disk", "children": [
		{"path": "/dev/test-int1", "type": "part", "fstype": "ext4", "mountpoints": ["/mnt/user"]},
		{"path": "/dev/test-int2", "type": "part", "fstype": "ext4", "mountpoints": ["/mnt/other"]},
		{"path": "/dev/test-int3", "type": "part", "fstype": "ext4", "mountpoints": ["/mnt/user3", "/mnt/extra"]},
		{"path": "/dev/test-int4", "type": "part", "fstype": "ext4", "mountpoints": ["/home"]},
		{"path": "/dev/test-int5", "type": "part", "fstype": "ext4", "mountpoints": [null]},
		{"path": "/dev/test-int6", "type": "part", "fstype": "crypto_LUKS", "children": [
			{"path": "/dev/mapper/test-data", "type": "crypt", "fstype": "ext4", "mountpoints": ["/mnt/enc"]}
		]}
	]}
]}`

USER_ENTRIES := [?]Fstab_Entry {
	{"/dev/test-int1", "/mnt/user"},
	{"/dev/test-wrong", "/mnt/other"}, // another device
	{"/dev/test-int2", "/mnt/elsewhere"}, // another mount point
	{"/dev/test-int3", "/mnt/user3"}, // /mnt/extra is not listed
	{"/dev/test-int4", "/home"},
	{"/dev/test-int5", "/mnt/idle"},
	{"/dev/mapper/test-data", "/mnt/enc"},
}

@(test)
test_parse_findmnt :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	text := `{"filesystems": [
		{"source": "/dev/a", "target": "/a", "options": "noauto,user"},
		{"source": "/dev/b", "target": "/b", "options": "users,noatime"},
		{"source": "/dev/c", "target": "/c", "options": "defaults"},
		{"source": "/dev/d", "target": "/d", "options": "nouser"},
		{"source": "/dev/e", "target": "/e", "options": "user,nouser"},
		{"source": "//host/f", "target": "/f", "options": "user=name,uid=1000"},
		{"source": null, "target": "/g", "options": "user"},
		{"source": "/dev/h", "target": "none", "options": null},
		{"source": "/dev/i", "target": "/i", "options": "nouser,user"}
	]}`
	entries, ok := parse_findmnt_json(text, virtual.arena_allocator(&arena))
	testing.expect(t, ok)
	expected := [?]Fstab_Entry{{"/dev/a", "/a"}, {"/dev/b", "/b"}, {"/dev/i", "/i"}}
	testing.expectf(t, slice.equal(entries, expected[:]), "got %v", entries)

	for invalid in ([]string{"", "[]", `{"blockdevices": []}`, `{"filesystems": [`}) {
		_, valid := parse_findmnt_json(invalid, virtual.arena_allocator(&arena))
		testing.expectf(t, !valid, "accepted %q", invalid)
	}
}

@(test)
test_user_mountable_partitions :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	disks, ok := parse_lsblk_json(USER_JSON, virtual.arena_allocator(&arena), USER_ENTRIES[:])
	testing.expect(t, ok)
	disk := disks[0]
	// /home makes it the system disk
	testing.expect_value(t, disk.protection, Protection.System)
	expect_paths(t, disk.fixed_mount_paths[:], {"/dev/test-int2", "/dev/test-int3", "/dev/test-int4"})

	// Refused without running any command
	for part in disk.partitions[1:5] {
		testing.expect_value(
			t,
			unmount_and_lock_partition(disk, part.path, part.state).message,
			"Cannot unmount /dev/test-int: it is the system disk (protected).",
		)
	}

	// Allowed: udisksctl runs, and fails because the device does not exist
	allowed := disk.partitions[0]
	result := unmount_and_lock_partition(disk, allowed.path, allowed.state)
	testing.expect(t, !result.success)
	testing.expectf(t, strings.has_prefix(result.message, "Failed to unmount /dev/test-int1"), "got %q", result.message)

	luks := disk.partitions[5]
	result = unmount_and_lock_partition(disk, luks.path, luks.state)
	testing.expectf(t, strings.has_prefix(result.message, "Failed to unmount /dev/mapper/test-data"), "got %q", result.message)

	// The whole disk stays protected even if everything mounted on it qualifies
	only_user := disk
	only_user.state = allowed.state
	testing.expect_value(
		t,
		unmount_and_lock_disk(only_user).message,
		"Cannot unmount /dev/test-int: it is the system disk (protected).",
	)
	testing.expect_value(
		t,
		power_off_disk(only_user).message,
		"Cannot power off /dev/test-int: it is the system disk (protected).",
	)

	// Without fstab entries every mount is fixed
	plain := parse(t, &arena, USER_JSON)
	expect_paths(t, plain[0].fixed_mount_paths[:], plain[0].mount_paths[:])
}

@(test)
test_home_marks_system_disk :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	disks := parse(t, &arena, `{"blockdevices": [{"name": "sda", "type": "disk", "hotplug": true,
		"mountpoints": ["/home"]}]}`)
	testing.expect_value(t, disks[0].protection, Protection.System)
}

@(test)
test_active_swap_is_protected :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	disks := parse(t, &arena, PROTECTION_JSON)
	swap, luks := disks[6], disks[7]

	// All of these finish without running any command
	testing.expect_value(
		t,
		power_off_disk(swap).message,
		"Cannot power off /dev/test-swap: swap is active on /dev/test-swap1 (run swapoff first).",
	)
	testing.expect_value(
		t,
		unmount_and_lock_disk(swap).message,
		"Nothing to unmount on /dev/test-swap: active swap on /dev/test-swap1 is protected.",
	)

	testing.expect_value(t, luks.crypt_unlocked_count, 1)
	testing.expect(t, !has_work(luks.state))
	testing.expect(t, !power_off_disk(luks).success)
	part := luks.partitions[0]
	testing.expect_value(
		t,
		unmount_and_lock_partition(luks, part.path, part.state).message,
		"Nothing to unmount on /dev/test-luks1: active swap on /dev/mapper/test-swap is protected.",
	)
}

@(test)
test_error_log :: proc(t: ^testing.T) {
	testing.expect_value(t, error_log_dir("/state", "/home/u"), "/state/diskpoff-tui")
	testing.expect_value(t, error_log_dir("", "/home/u"), "/home/u/.local/state/diskpoff-tui")
	testing.expect_value(t, error_log_dir("relative", "/home/u"), "/home/u/.local/state/diskpoff-tui")
	testing.expect_value(t, error_log_dir("", ""), "")

	temp, temp_err := os.make_directory_temp("", "diskpoff-test-*", context.temp_allocator)
	testing.expect(t, temp_err == nil)
	defer os.remove_all(temp)

	dir := strings.concatenate({temp, "/a/b"}, context.temp_allocator)
	testing.expect(t, append_to_log(dir, "first"))
	testing.expect(t, append_to_log(dir, "second"))

	path := strings.concatenate({dir, "/errors.log"}, context.temp_allocator)
	data, read_err := os.read_entire_file(path, context.temp_allocator)
	testing.expect(t, read_err == nil)
	lines := strings.split_lines(strings.trim_space(string(data)), context.temp_allocator)
	testing.expect_value(t, len(lines), 2)
	testing.expect(t, strings.has_suffix(lines[0], "Z first"))
	testing.expect(t, strings.has_suffix(lines[1], "Z second"))
}

@(private = "file")
expect_mountable :: proc(t: ^testing.T, disk: Disk_Info, candidates, mounted: []string, loc := #caller_location) {
	actual_candidates := make([dynamic]string, context.temp_allocator)
	actual_mounted := make([dynamic]string, context.temp_allocator)
	collect_mountable_for_disk(disk, &actual_candidates, &actual_mounted)
	expect_paths(t, actual_candidates[:], candidates, loc)
	expect_paths(t, actual_mounted[:], mounted, loc)
}

@(test)
test_mount_candidates :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)

	sample := parse(t, &arena, SAMPLE_JSON)
	expect_mountable(t, sample[0], {}, {"/dev/sdb1"})
	expect_mountable(t, sample[1], {}, {"/dev/mapper/luks-backup"})
	testing.expect_value(t, mount_disk_partitions(sample[0]).message, "All partitions on /dev/sdb are already mounted.")

	complex := parse(t, &arena, COMPLEX_JSON)
	expect_mountable(t, complex[0], {}, {"/dev/nvme0n1p1", "/dev/mapper/vg-root"})
	expect_mountable(t, complex[1], {"/dev/sdd"}, {})

	swap := parse(t, &arena, SWAP_JSON)
	expect_mountable(t, swap[0], {"/dev/sde1", "/dev/sde3"}, {})
	testing.expect_value(t, mount_disk_partitions(swap[1]).message, "No mountable partitions found on /dev/sdf.")

	whole := parse(t, &arena, WHOLE_DISK_JSON)
	expect_mountable(t, whole[0], {}, {})
	expect_mountable(t, whole[1], {}, {})
	expect_mountable(t, whole[2], {}, {})
	expect_mountable(t, whole[3], {"/dev/sdd"}, {})
}

@(test)
test_idle_partition_unmount :: proc(t: ^testing.T) {
	result := unmount_and_lock_partition({}, "/dev/test-sdd1", {})
	testing.expect(t, result.success)
	testing.expect_value(t, result.message, "Nothing is mounted or unlocked on /dev/test-sdd1.")
}

@(test)
test_invalid_json :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	for text in ([]string{"", "{ invalid json }", "[]", `{"blockdevices": 1}`, `{"blockdevices": [`}) {
		_, ok := parse_lsblk_json(text, virtual.arena_allocator(&arena))
		testing.expectf(t, !ok, "accepted %q", text)
	}
}

@(test)
test_control_characters_are_removed :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	text := `{"blockdevices": [{"name": "sda", "type": "disk", "model": "a\u001b[2Jb\nc\u009bd"}]}`
	disks := parse(t, &arena, text)
	testing.expect_value(t, disks[0].name, "a [2Jb c d")
}

@(test)
test_format_operation_error :: proc(t: ^testing.T) {
	testing.expect_value(t, format_operation_error("mount", "/dev/sdb1", " "), "Failed to mount /dev/sdb1.")
	testing.expect_value(
		t,
		format_operation_error("unmount", "/dev/sdb1", "Error unmounting /dev/sdb1: target is busy\n"),
		"Failed to unmount /dev/sdb1: target is busy",
	)
	daemon_error :=
		"Error unlocking /dev/sdb1: GDBus.Error:org.freedesktop.UDisks2.Error.Failed: " +
		"Error unlocking /dev/sdb1: Failed to activate device: Incorrect passphrase."
	testing.expect_value(
		t,
		format_operation_error("unlock", "/dev/sdb1", daemon_error),
		"Failed to unlock /dev/sdb1: Failed to activate device: Incorrect passphrase.",
	)
	power_error :=
		"Error powering off drive: GDBus.Error:org.freedesktop.UDisks2.Error.Failed: " +
		"Error powering off drive: The drive is busy"
	testing.expect_value(
		t,
		format_operation_error("power off", "/dev/sdb", power_error),
		"Failed to power off /dev/sdb: The drive is busy",
	)
}

@(test)
test_run_command :: proc(t: ^testing.T) {
	// Much more output than fits into a pipe buffer, on both streams
	script := "head -c 300000 /dev/zero | tr '\\0' a; head -c 200000 /dev/zero | tr '\\0' b >&2; exit 3"
	result := run_command({"sh", "-c", script}, "test")
	testing.expect_value(t, result.exit_code, 3)
	testing.expect_value(t, len(result.output), 300000)
	testing.expect_value(t, len(result.error), 200000)

	missing := run_command({"/nonexistent/command"}, "test")
	testing.expect(t, missing.exit_code != 0)
	testing.expect(t, missing.error != "")
}

@(test)
test_layout_and_truncation :: proc(t: ^testing.T) {
	cols := column_layout(100)
	testing.expect_value(t, cols, Column_Layout{dev = 25, name = 26, serial = 18, mnt = 28})
	testing.expect_value(t, truncate_or_pad("abc", 5), "abc  ")
	testing.expect_value(t, truncate_or_pad("└─ abcdef", 6), "└─ ...")
	testing.expect_value(t, truncate_or_pad("abcdef", 2), "ab")
}

@(test)
test_run_command_input :: proc(t: ^testing.T) {
	input := "pass phrase\twith ünïcode, no newline"
	result := run_command({"sh", "-c", "cat; printf '|'"}, "test", input = transmute([]byte)input)
	testing.expect_value(t, result.exit_code, 0)
	testing.expect_value(t, result.output, "pass phrase\twith ünïcode, no newline|")
}

@(test)
test_unlock_failure :: proc(t: ^testing.T) {
	secret := "secret"
	result := unlock_device("/dev/test-locked", transmute([]byte)secret)
	testing.expect(t, !result.success)
	testing.expectf(t, strings.has_prefix(result.message, "Failed to unlock /dev/test-locked"), "got %q", result.message)
	testing.expect(t, !strings.contains(result.message, secret))
}

// A locked, an unlocked with a locked one inside, and an unlocked LVM without active volumes
LOCKED_JSON :: `{"blockdevices": [
	{"path": "/dev/test-a", "type": "disk", "children": [
		{"path": "/dev/test-a1", "type": "part", "fstype": "crypto_LUKS"},
		{"path": "/dev/test-a2", "type": "part", "fstype": "crypto_LUKS", "children": [
			{"path": "/dev/mapper/test-outer", "type": "crypt", "fstype": "crypto_LUKS"}
		]},
		{"path": "/dev/test-a3", "type": "part", "fstype": "crypto_LUKS", "children": [
			{"path": "/dev/mapper/test-pv", "type": "crypt", "fstype": "LVM2_member"}
		]}
	]},
	{"path": "/dev/test-b", "type": "disk", "fstype": "crypto_LUKS"},
	{"path": "/dev/test-c", "type": "disk", "fstype": "crypto_LUKS", "children": [
		{"path": "/dev/mapper/test-c", "type": "crypt", "fstype": "ext4"}
	]}
]}`

@(test)
test_locked_containers :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	disks := parse(t, &arena, LOCKED_JSON)

	expected := [][]string{{"/dev/test-a1", "/dev/mapper/test-outer"}, {"/dev/test-b"}, {}}
	for disk, i in disks {
		locked := make([dynamic]string, context.temp_allocator)
		collect_locked_for_disk(disk, &locked)
		expect_paths(t, locked[:], expected[i])
	}

	inner, found := find_partition(disks[0].partitions, "/dev/mapper/test-outer")
	testing.expect(t, found)
	testing.expect(t, is_locked_luks(inner))
	_, missing := find_partition(disks[0].partitions, "/dev/test-none")
	testing.expect(t, !missing)

	// Inactive LVM is not passed to udisksctl
	lvm, _ := find_partition(disks[0].partitions, "/dev/test-a3")
	testing.expect_value(t, mount_partition_tree(lvm).message, "No mountable partitions found on /dev/test-a3.")
}

@(private = "file")
test_screen_text :: proc(app: ^App) -> string {
	b := strings.builder_make(context.temp_allocator)
	for y in 0 ..< app.tui_app.canvas.height {
		strings.write_string(&b, tui.canvas_row_text(&app.tui_app.canvas, y))
		strings.write_byte(&b, '\n')
	}
	return strings.to_string(b)
}

@(private = "file")
test_pump :: proc(app: ^App) -> (keep_running: bool) {
	keep_running = true
	for ev in tui.app_poll(&app.tui_app, 0) {
		if ev.kind == .Timer {
			break
		}
		if !app_handle_event(app, ev) {
			keep_running = false
			break
		}
	}
	tui.app_draw(&app.tui_app)
	return
}

@(private = "file")
test_load_sample_disks :: proc(t: ^testing.T, app: ^App) {
	disks, ok := parse_lsblk_json(SAMPLE_JSON, virtual.arena_allocator(&app.disk_arenas[0]))
	testing.expect(t, ok)
	app.active_arena = 0
	app.disks = disks
	rebuild_rows(app)
	tui.app_draw(&app.tui_app)
}

@(test)
test_ui_render_and_navigation :: proc(t: ^testing.T) {
	be: tui.Test_Backend
	tui.test_backend_init(&be, 100, 24)
	defer tui.test_backend_destroy(&be)

	app: App
	app_init(&app, tui.test_backend(&be))
	defer app_destroy(&app)

	test_load_sample_disks(t, &app)
	screen := test_screen_text(&app)
	for want in ([]string{"Device", "Model / Name", "Serial", "/dev/sdb", "/dev/sdc", "Mount", "Quit"}) {
		testing.expectf(t, strings.contains(screen, want), "%q missing from screen:\n%s", want, screen)
	}

	// Move down to /dev/sdc with 'j' and expand with Enter
	tui.test_backend_feed(&be, "j\r")
	testing.expect(t, test_pump(&app))
	testing.expect_value(t, app.list_model.selected, 1)
	screen = test_screen_text(&app)
	testing.expect(t, strings.contains(screen, "/dev/sdc1"))
	testing.expect(t, strings.contains(screen, "/dev/mapper/"))
	testing.expect(t, strings.contains(screen, "/mnt/backup"))
	testing.expect_value(t, len(app.rows), 4)
	testing.expect_value(t, app.rows[3].path, "/dev/mapper/luks-backup")

	// Move up to /dev/sdb with 'k', expand, then collapse
	tui.test_backend_feed(&be, "k\r")
	testing.expect(t, test_pump(&app))
	testing.expect_value(t, app.list_model.selected, 0)
	testing.expect(t, strings.contains(test_screen_text(&app), "/dev/sdb1"))

	tui.test_backend_feed(&be, "\r")
	testing.expect(t, test_pump(&app))
	testing.expect(t, !strings.contains(test_screen_text(&app), "/dev/sdb1"))
}

@(test)
test_ui_resize_and_ascii_theme :: proc(t: ^testing.T) {
	be: tui.Test_Backend
	tui.test_backend_init(&be, 100, 20)
	defer tui.test_backend_destroy(&be)

	app: App
	app_init(&app, tui.test_backend(&be))
	defer app_destroy(&app)

	test_load_sample_disks(t, &app)
	tui.test_backend_feed(&be, "\r")
	testing.expect(t, test_pump(&app))

	// Resize to 80x16
	tui.test_backend_resize(&be, 80, 16)
	testing.expect(t, test_pump(&app))
	testing.expect_value(t, tui.app_screen_size(&app.tui_app), tui.Size{80, 16})
	testing.expect(t, app.last_table_w < 80)

	// Switch to Turbo Vision (ASCII) theme (index 1)
	testing.expect(t, app_handle_event(&app, tui.event_of(.Activated, CMD_THEME_BASE + 1)))
	tui.app_draw(&app.tui_app)
	screen := test_screen_text(&app)
	testing.expect(t, strings.contains(screen, "+- /dev/sdb1"))
	testing.expect(t, !strings.contains(screen, "└─"))
	testing.expect(t, !strings.contains(screen, "│"))
}

@(test)
test_ui_quit_keys :: proc(t: ^testing.T) {
	for input in ([]string{"q", "\x1b"}) {
		be: tui.Test_Backend
		tui.test_backend_init(&be, 80, 20)
		defer tui.test_backend_destroy(&be)

		app: App
		app_init(&app, tui.test_backend(&be))
		defer app_destroy(&app)
		tui.app_draw(&app.tui_app)

		tui.test_backend_feed(&be, input)
		// Flush pending Escape on second poll if needed
		keep := test_pump(&app)
		if keep {
			keep = test_pump(&app)
		}
		testing.expectf(t, !keep, "expected %q to quit", input)
	}
}

@(test)
test_config_dir :: proc(t: ^testing.T) {
	testing.expect_value(t, config_dir("/cfg", "/home/u"), "/cfg/diskpoff-tui")
	testing.expect_value(t, config_dir("", "/home/u"), "/home/u/.config/diskpoff-tui")
	testing.expect_value(t, config_dir("relative", "/home/u"), "/home/u/.config/diskpoff-tui")
	testing.expect_value(t, config_dir("", ""), "")
}

@(test)
test_config_parse_load_save :: proc(t: ^testing.T) {
	parsed := parse_config("# comment\n\nunknown = 123\n  theme = Turbo Vision (ASCII)  \r\n")
	testing.expect_value(t, parsed.theme, "Turbo Vision (ASCII)")

	testing.expect_value(t, parse_config("theme=\n").theme, "")
	testing.expect_value(t, parse_config("no equals sign\n").theme, "")

	temp, temp_err := os.make_directory_temp("", "diskpoff-cfg-test-*", context.temp_allocator)
	testing.expect(t, temp_err == nil)
	defer os.remove_all(temp)

	dir := strings.concatenate({temp, "/sub/dir"}, context.temp_allocator)
	testing.expect_value(t, load_config(dir).theme, "")
	testing.expect_value(t, load_config("").theme, "")
	testing.expect(t, !save_config("", Config{theme = "x"}))

	testing.expect(t, save_config(dir, Config{theme = "Turbo Vision (ASCII)"}))
	testing.expect_value(t, load_config(dir).theme, "Turbo Vision (ASCII)")
}

@(test)
test_ui_theme_persistence :: proc(t: ^testing.T) {
	temp, temp_err := os.make_directory_temp("", "diskpoff-theme-test-*", context.temp_allocator)
	testing.expect(t, temp_err == nil)
	defer os.remove_all(temp)

	themes := tui.BUILTIN_THEMES
	expected_name := themes[1]().name

	{
		be: tui.Test_Backend
		tui.test_backend_init(&be, 80, 20)
		defer tui.test_backend_destroy(&be)

		app: App
		app_init(&app, tui.test_backend(&be), config_dir = temp)
		defer app_destroy(&app)

		testing.expect(t, app_handle_event(&app, tui.event_of(.Activated, CMD_THEME_BASE + 1)))
		testing.expect_value(t, app.active_theme, 1)
	}

	cfg := load_config(temp)
	testing.expect_value(t, cfg.theme, expected_name)

	restored, ok := find_theme_by_name(cfg.theme)
	testing.expect(t, ok)
	testing.expect_value(t, restored.name, expected_name)

	{
		be: tui.Test_Backend
		tui.test_backend_init(&be, 80, 20)
		defer tui.test_backend_destroy(&be)

		app: App
		app_init(&app, tui.test_backend(&be), theme = restored, config_dir = temp)
		defer app_destroy(&app)

		testing.expect_value(t, app.active_theme, 1)
		testing.expect_value(t, tui.app_theme(&app.tui_app).name, expected_name)
	}
}
