# diskpoff-tui

A terminal user interface (TUI) for managing removable disk devices on Linux, using `lsblk`,
`findmnt` and `udisksctl`. Written in [Odin](https://odin-lang.org) using the
[ovisiotui](../ovisiotui) TUI library (imported via Odin's `shared` collection).

## Features

- **Device overview and tree expansion**: lists disk devices with their path, model, serial number,
  and count of mounted filesystems plus unlocked LUKS containers. Expanding a device shows its
  partition tree.
- **Partition management**: mounts, unmounts and locks a single partition or all partitions of a disk.
- **LUKS**: `M` on a locked container asks for its passphrase and unlocks it. `U` unmounts
  everything inside a container and locks it. See [LUKS](#luks).
- **Safe power off**: unmounts and locks everything on a disk, then runs `udisksctl power-off`.
  It refuses to do anything if swap is active on the disk.
- **Menu bar, themes and mouse support**: top menu bar (`F10`) for device actions, runtime theme
  switching (including ASCII and monochrome themes), and help; full mouse support (click,
  double-click to expand/collapse, scroll wheel, scrollbar, menus and status bar).
- **Version**: the main pane title shows the commit the binary was built from, with `-dirty` added
  if there were uncommitted changes.
- **Status line**: shows a spinner while a command runs, and reports errors.
- **Config file**: the selected theme is saved to
  `$XDG_CONFIG_HOME/diskpoff-tui/config` (by default `~/.config/diskpoff-tui/config`).
- **Error log**: errors are appended, with UTC timestamps, to
  `$XDG_STATE_HOME/diskpoff-tui/errors.log` (by default `~/.local/state/diskpoff-tui/errors.log`).

## Protection

Everything is listed, but not everything can be unmounted or powered off.

- **System disk** (marked `[system]`): a disk holding `/`, `/boot`, `/boot/efi`, `/efi`, `/home`,
  `/usr` or `/var`, even if it is external. `U` and `P` are refused for the disk and its partitions,
  except as described below.
- **Internal disk** (marked `[internal]`): a disk that `lsblk` reports as neither hotplug nor
  removable, and not connected over USB. `U` and `P` are refused in the same way. `M` still works,
  including unlocking. A container unlocked this way cannot be locked again from the TUI.
- **Swap partitions**: `U` is refused on them. While swap is active, `P` is refused for its disk,
  and `U` on the disk unmounts the rest but does not lock a LUKS container that holds the swap.

**User-mountable partitions:** on a system or internal disk, `U` on a partition row works if
`/etc/fstab` lets users mount what is mounted there (option `user` or `users`):

- Every place where the filesystem is mounted must be the mount point of such an entry for that
  device, and must not be one of the system mount points above.
- If the row has several mounted filesystems below it, all of them must qualify.
- LUKS containers are left unlocked.
- `U` on the disk row and `P` are still refused.

`udisksctl` applies its own permission checks. With `user`, as opposed to `users`, unmounting a
filesystem that someone else (such as root) mounted can fail. fstab is read with `findmnt`; if that
fails, the error is logged and nothing on a protected disk can be unmounted.

A SATA port with hotplug enabled in the firmware makes its disk count as external. An external disk
that is reported as none of hotplug, removable or USB counts as internal.

Before `M`, `U` and `P` the disks are queried again. Nothing is done if the selected device is gone,
or its disk has a different name or serial number. Keys typed while an operation runs are ignored.

## LUKS

What `M` does depends on the selected row:

- **Locked container**: asks for the passphrase and unlocks it. Nothing is mounted yet.
- **Unlocked container** (or an LVM volume with others below it): mounts everything inside it.
- **Disk**: mounts the other partitions, then asks for the passphrase of each locked container in
  turn, and mounts what is inside after unlocking it.

The passphrase is entered in a modal password dialog, shown as `*`. `Enter` unlocks, `Backspace` /
`Delete` edit, `Ctrl+U` clears before the cursor. `Esc` skips the container, and cancels if it is
the last one. A failed unlock or mount stops there; press `M` again to retry.

The passphrase is passed to `udisksctl unlock` through a pipe, not in its arguments or in a file,
cannot be copied to the clipboard, is explicitly wiped from memory after use, and is not written to
the error log. Unlocking with a key file is not supported.

## Known limitations

- Locking a LUKS container fails if LVM volumes inside it are still active.
- LVM volumes inside a LUKS container may become active only after the unlock has finished. If
  they are not mounted, press `M` again.
- A device mounted in several places may need `U` more than once.

## Keybindings

| Key                | Action                                                            |
|--------------------|-------------------------------------------------------------------|
| `J` / `Down`       | Move selection down                                               |
| `K` / `Up`         | Move selection up                                                 |
| `PgUp` / `PgDn`    | Move by a page                                                    |
| `Home` / `End`     | Jump to the first or last row                                     |
| `Enter` / Dbl-click| Expand or collapse the selected device                            |
| `M`                | Mount the device or the selected partition, or unlock LUKS        |
| `U`                | Unmount and lock the whole device, or the selected partition      |
| `P`                | Unmount, lock and power off the device (also from a partition row) |
| `R`                | Refresh the device list                                           |
| `F10`              | Open the top menu bar (Device, Theme, Help)                       |
| `F1`               | Show keybindings help                                             |
| `Q` / `Esc`        | Quit                                                              |

`Ctrl+C` also quits, including while a command is running.

## Build and run

```bash
make
./build/diskpoff-tui
```

The `Makefile` expects `ovisiotui` in `SHARED_PATH` (default `..`, passed via
`-collection:shared`), and passes the current commit hash to the compiler as the version shown in
the TUI. Override `SHARED_PATH=/path/to/parent` if `ovisiotui` lives elsewhere.

For a smaller binary, run `make release`. It optimizes for size and strips symbols; runtime checks
stay enabled.

`make small` makes the smallest build. On top of `release` it packs relocations (needs glibc 2.36
or later), and panic messages lose their file and line. Runtime checks stay enabled.

To run the tests:

```bash
make test
```

## Initial differences from the D version (not updated as more features and fixes are added)

- Active swap no longer counts as mounted, so it is never passed to `udisksctl unmount`.
- `P` on a disk with active swap shows an error before anything is unmounted.
- Command output is read while the command runs, so a large output cannot hang the program.
- Output of `lsblk` that cannot be parsed is reported as an error, and the old list is kept.
- `M` skips swap or a locked LUKS container placed directly on an unpartitioned disk.
- Control characters in volume labels and command output are replaced with spaces.

## TODO

See [TODO.md](TODO.md).

## License

GPLv3
