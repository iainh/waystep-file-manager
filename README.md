# WayStep File Manager

A spatial file manager for WayStep: BeOS's Tracker as NeXTSTEP might have
drawn it, built with WayStep's port of WINGs and written in Zig.

## How it works

- **One window per folder.** Opening a folder that is already open brings
  its window forward, even from another launch. Each window remembers its
  size, view, sort order, hidden-file setting and where its icons were put.
  A folder renamed or moved keeps all that, and its open window follows
  it; one put in the Trash or deleted closes its window.
- **Three views:** large icons (with thumbnails of pictures, and names
  wrapped onto two lines, or all of the name when one alone is
  selected), mini icons and a list with sortable columns.
- **Icons stay where they are put.** Moving an icon fixes every icon's
  place; with Keep Aligned (on by default) a dropped icon snaps to the
  nearest grid cell, or the next free one when that is taken. Clean Up
  lays them out again in the sort order.
- **Spring-loaded folders:** a drag that rests on a folder opens its
  window, so the drag can go on into it; windows opened this way close
  again when the drag goes back out of them or ends.
- **Tracker's navigation menus:** the path button and the Contents and Go
  entries cascade through folders without opening windows, and an item's
  Move To, Copy To and Make Link In menus file it in any folder they
  reach.
- **NeXT-style windows:** the items reach the window's edges, with the
  scroller on the left when they overflow, and a status bar with the
  path button, item count and free space.
- **File work:** rename in place (click a selected name, or F2), New
  Folder, New from Template, Duplicate, Make Link, Cut, Copy and Paste
  (shared with GNOME and KDE file managers), Move to Trash, Restore and
  Empty Trash. Copies and moves run on a worker thread with a progress
  panel that asks what to do when a name is taken.
- **Selecting and sizing:** Select picks the items whose names start
  with, end with, contain or match a wildcard pattern, and Invert
  Selection the rest. Resize to Fit sizes a window to its items.
- **Get Info** shows size, dates, owner and permissions, which can be
  changed, and the application that opens the file. A picture dropped
  on a folder's icon there becomes the folder's icon, kept in its
  `.directory` file as Dolphin keeps it; Revert Icon puts it back.
- **Disks window** (`--disks`): Home, the file system, the volumes
  UDisks knows of, mounted or not, network shares and the Trash. As in
  GNOME Files, the system's own partitions, swap, and volumes UDisks
  marks to be ignored or as the system's are left out. Opening a volume
  mounts it and opens its folder; an encrypted one asks for its
  passphrase first. A volume's menu has Mount or Unlock, Unmount, and
  for a removable drive Eject and Power Off, which unmount and lock its
  volumes first. polkit asks for a password through the session's agent
  when one is needed, and the windows keep working while it does. The
  window follows drives as they are plugged in and taken out.

## Keys

| Key | Action |
| --- | --- |
| Return, Ctrl+O, Ctrl+Down | Open (with Alt: and close this window) |
| Ctrl+Up, Backspace | Open the parent folder |
| F2, Ctrl+E | Rename |
| Ctrl+I | Get Info |
| Ctrl+N | New Folder |
| Ctrl+D / Ctrl+L | Duplicate / Make Link |
| Ctrl+X / C / V | Cut / Copy / Paste |
| Delete | Move to Trash (Shift+Delete deletes) |
| Ctrl+1 / 2 / 3 | Icons / Mini Icons / List |
| Ctrl+H | Show hidden files |
| Ctrl+K | Clean Up |
| Shift+Ctrl+A / Shift+Ctrl+I | Select / Invert Selection |
| Ctrl+Y | Resize to Fit |
| Ctrl+R | Open a terminal here |
| Menu, F10, right click | The item or window menu |

## Building

Needs Zig 0.17, [wstk](https://github.com/iainh/wstk), the WayStep Toolkit, which `zig build`
fetches at the version `build.zig.zon` pins (`zig build --fork=../wstk`
uses a checkout instead), and the development
files for wayland-client, xkbcommon, freetype, fontconfig, libpng,
libjpeg, libmagic, librsvg, gdk-pixbuf and dbus-1.

```sh
zig build            # zig-out/bin/waystep-file-manager
zig build test
scripts/disks-test.sh  # the Disks window against a fake UDisks
```

The file manager links libdbus (dbus-1) to reach UDisks on the system
bus. `scripts/disks-test.sh` needs unshare, dbus-run-session, Python 3
with PyGObject and WayStep built beside this tree; it never reaches the
real UDisks or polkit.

## Dragging

Dragging icons onto a folder or another window moves them there, or
copies them to another file system; Ctrl copies and Alt makes links.
Dragging with the right button asks on the drop whether to move, copy or
link them, as Tracker does; a right click without a drag opens the item's
menu when the button comes up, or when it is held. Drags
use Wayland drag and drop, so files can be dropped into other programs
too. On a compositor without it, drags between the file manager's own
windows are followed by hand.
