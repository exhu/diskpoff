# TODO

- [ ] **Recheck the poweroff bug** reported against the D version: "on the screen tries to poweroff
  all partitions even when they are not mounted". Test with a removable drive that has nothing
  mounted: `P` should power it off without trying to unmount or lock anything first. The swap fix
  may have removed the cause, but this is unconfirmed. If it still happens, note the status line text
  and the `lsblk -J` output for the drive.
- [ ] **Protect the system disk.** Internal disks are listed too. Active swap blocks `P`, but nothing
  stops `U` from trying to unmount `/boot` and the other filesystems of the system disk, and a system
  disk without active swap is not protected from `P` either. Options:
  - list only removable or hotplug disks (check with real drives, as some external drives may not be
    flagged as removable);
  - block `U` and `P` on the disk that holds `/`, including for its partitions.
- [ ] Review the code (the D original was fully generated from `diskpoff-tui-d/spec.md`).
- [ ] Write errors to a log file.
