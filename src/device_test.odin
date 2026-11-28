package main

import "core:mem/virtual"
import "core:slice"
import "core:testing"

SAMPLE_JSON :: `{"blockdevices": [
	{"name": "sdb", "path": "/dev/sdb", "model": "Ultra USB 3.0", "serial": "AA010928374",
	 "hotplug": true, "rm": true, "type": "disk", "mountpoints": [null], "size": "28.8G",
	 "vendor": "SanDisk", "children": [
		{"name": "sdb1", "path": "/dev/sdb1", "type": "part", "mountpoints": ["/media/user/SANDISK"],
		 "fstype": "vfat", "size": "28.8G", "label": "SANDISK"}
	]},
	{"name": "sdc", "path": "/dev/sdc", "model": "Portable SSD", "serial": "1122334455",
	 "type": "disk", "mountpoints": [null], "size": "500G", "vendor": "Samsung", "children": [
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
	expect_paths(t, nvme.partitions[1].crypt_lock_paths[:], {"/dev/nvme0n1p2"})

	sdd := disks[1]
	testing.expect_value(t, sdd.name, "sdd")
	testing.expect_value(t, sdd.serial, "-")
	testing.expect_value(t, total_mounted_or_unlocked(sdd.state), 0)
	testing.expect_value(t, len(sdd.partitions), 0)
}

@(test)
test_power_off_refused_with_active_swap :: proc(t: ^testing.T) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	disks := parse(t, &arena, COMPLEX_JSON)

	// Fails before running any command
	result := power_off_disk(disks[0])
	testing.expect(t, !result.success)
	testing.expect_value(
		t,
		result.message,
		"Cannot power off /dev/nvme0n1: swap is active on /dev/mapper/vg-swap (run swapoff first).",
	)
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
	result := unmount_and_lock_partition("/dev/sdd1", {})
	testing.expect(t, result.success)
	testing.expect_value(t, result.message, "Partition /dev/sdd1 is not mounted or unlocked.")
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
test_parse_key :: proc(t: ^testing.T) {
	check :: proc(t: ^testing.T, input: string, code: Key_Code, consumed: int, loc := #caller_location) {
		bytes := transmute([]byte)input
		key, n := parse_key(bytes)
		testing.expect_value(t, key.code, code, loc = loc)
		testing.expect_value(t, n, consumed, loc = loc)
	}
	check(t, "j", .Char, 1)
	check(t, "\r", .Enter, 1)
	check(t, "\e", .Escape, 0)
	check(t, "\e\e", .Escape, 1)
	check(t, "\e[A", .Up, 3)
	check(t, "\eOB", .Down, 3)
	check(t, "\e[5~", .Page_Up, 4)
	check(t, "\e[6~j", .Page_Down, 4)
	check(t, "\e[H", .Home, 3)
	check(t, "\e[4~", .End, 4)
	check(t, "\e[1;5C", .Unknown, 6)
	check(t, "\e[5", .Unknown, 0)
}

@(test)
test_layout_and_truncation :: proc(t: ^testing.T) {
	cols := column_layout(100)
	testing.expect_value(t, cols, Column_Layout{dev = 25, name = 24, serial = 18, mnt = 28})
	testing.expect_value(t, truncate_or_pad("abc", 5), "abc  ")
	testing.expect_value(t, truncate_or_pad("└─ abcdef", 6), "└─ ...")
	testing.expect_value(t, truncate_or_pad("abcdef", 2), "ab")
}
