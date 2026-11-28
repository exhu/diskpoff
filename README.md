# diskpoff-tui

A terminal user interface (TUI) for managing removable disk devices on Linux, using `lsblk` and
`udisksctl`. Written in [Odin](https://odin-lang.org) with only its `base` and `core` libraries.
It is a port of the D program in `diskpoff-tui-d/`.

## Features

- **Device overview and tree expansion**: lists disk devices with their path, model, serial number,
  and count of mounted filesystems plus unlocked LUKS containers. Expanding a device shows its
  partition tree.
- **Partition management**: mounts, unmounts and locks a single partition or all partitions of a disk.
- **Safe power off**: unmounts and locks everything on a disk, then runs `udisksctl power-off`.
  It refuses to do anything if swap is active on the disk.
- **Status line**: shows a spinner while a command runs, and reports errors.
- **Error log**: errors are appended, with UTC timestamps, to
  `$XDG_STATE_HOME/diskpoff-tui/errors.log` (by default `~/.local/state/diskpoff-tui/errors.log`).

## Protection

Everything is listed, but not everything can be unmounted or powered off.

- **System disk** (marked `[system]`): a disk holding `/`, `/boot`, `/boot/efi`, `/efi`, `/usr` or
  `/var`, even if it is external. `U` and `P` are refused for the disk and its partitions.
- **Internal disk** (marked `[internal]`): a disk that `lsblk` reports as neither hotplug nor
  removable, and not connected over USB. `U` and `P` are refused in the same way. `M` still works,
  but what it mounts there cannot be unmounted in this program.
- **Swap partitions**: `U` is refused on them. While swap is active, `P` is refused for its disk,
  and `U` on the disk unmounts the rest but does not lock a LUKS container that holds the swap.

A SATA port with hotplug enabled in the firmware makes its disk count as external. An external disk
that is reported as none of hotplug, removable or USB counts as internal.

Before `M`, `U` and `P` the disks are queried again. Nothing is done if the selected device is gone,
or its disk has a different name or serial number. Keys typed while an operation runs are ignored.

## Known limitations

- Locking a LUKS container fails if LVM volumes inside it are still active.
- A device mounted in several places may need `U` more than once.

## Keybindings

| Key                | Action                                                            |
|--------------------|-------------------------------------------------------------------|
| `J` / `Down`       | Move selection down                                               |
| `K` / `Up`         | Move selection up                                                 |
| `PgUp` / `PgDn`    | Move by a page                                                    |
| `Home` / `End`     | Jump to the first or last row                                     |
| `Enter`            | Expand or collapse the selected device                            |
| `M`                | Mount all partitions (except swap), or the selected partition     |
| `U`                | Unmount and lock the whole device, or the selected partition      |
| `P`                | Unmount, lock and power off the device (also from a partition row) |
| `R`                | Refresh the device list                                           |
| `Q` / `Esc`        | Quit                                                              |

`Ctrl+C` also quits, including while a command is running.

## Build and run

```bash
mkdir -p build
odin build src -out:build/diskpoff-tui
./build/diskpoff-tui
```

To run the tests:

```bash
odin test src -out:build/diskpoff-test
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
