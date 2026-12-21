# TODO

- [ ] add prepare-release skill, semantic versioning, CHANGELOG.md
- [x] support luks lock and unlock work as mount/unmount (M on locked luks asks for password, U on luks unmounts dependent mounted volumes and locks)
  - Tested with stub commands, and `udisksctl unlock` alone with a loop device. A test in the TUI
    with a real removable LUKS drive is still needed.
- [x] allow partitions which are user mountable (via /etc/fstab entry) event when they point to internal drive to be unmountable via TUI
- [ ] **Recheck the poweroff bug** reported against the D version: "on the screen tries to poweroff
  all partitions even when they are not mounted". Test with a removable drive that has nothing
  mounted: `P` should power it off without trying to unmount or lock anything first. The swap fix
  may have removed the cause, but this is unconfirmed. If it still happens, note the status line text
  and the `lsblk -J` output for the drive.
  - Rechecked with stub commands: `P` on an idle USB disk runs only `udisksctl power-off`. The test
    with a real drive is still needed.
- [x] Protect the system disk, internal disks and swap partitions (see README).
- [x] Review the code (the D original was fully generated from `diskpoff-tui-d/spec.md`).
- [x] Write errors to a log file.
