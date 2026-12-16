# WayStep File Manager

A spatial file manager for WayStep: BeOS's Tracker as NeXTSTEP might have
drawn it, built with WayStep's port of WINGs and written in Zig.

## How it works

- **One window per folder.** Opening a folder that is already open brings
  its window forward, even from another launch. Each window remembers its
  size, view, sort order, hidden-file setting and where its icons were put.
- **Three views:** large icons (with thumbnails of pictures, and names
  wrapped onto two lines, or all of a selected one's), mini icons and a
  list with sortable columns.
- **Icons stay where they are put.** Moving an icon fixes every icon's
  place; with Keep Aligned (on by default) a dropped icon snaps to the
  nearest grid cell, or the next free one when that is taken. Clean Up
  lays them out again in the sort order.
- **Spring-loaded folders:** a drag that rests on a folder opens its
  window, so the drag can go on into it; windows opened this way close
  again when the drag goes back out of them or ends.
- **Tracker's navigation menus:** the path button and the Contents and Go
  entries cascade through folders without opening windows.
- **NeXT-style windows:** the items reach the window's edges, with the
  scroller on the left when they overflow, and a status bar with the
  path button, item count and free space.
- **File work:** rename in place (click a selected name, or F2), New
  Folder, New from Template, Duplicate, Make Link, Cut, Copy and Paste
  (shared with GNOME and KDE file managers), Move to Trash, Restore and
  Empty Trash. Copies and moves run on a worker thread with a progress
  panel that asks what to do when a name is taken.
- **Get Info** shows size, dates, owner and permissions, which can be
  changed, and the application that opens the file. A picture dropped
  on a folder's icon there becomes the folder's icon, kept in its
  `.directory` file as Dolphin keeps it; Revert Icon puts it back.
- **Disks window** (`--disks`): Home, the file system, mounted volumes
  (with Unmount) and the Trash.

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
| Ctrl+R | Open a terminal here |
| Menu, F10, right click | The item or window menu |

## Building

Needs Zig 0.17, [wstk](https://github.com/iainh/wstk), the WayStep Toolkit, which `zig build`
fetches at the version `build.zig.zon` pins (`zig build --fork=../wstk`
uses a checkout instead), and the development
files for wayland-client, xkbcommon, freetype, fontconfig, libpng,
libjpeg, libmagic, librsvg and gdk-pixbuf.

```sh
zig build            # zig-out/bin/waystep-file-manager
zig build test
```

## Dragging

Dragging icons onto a folder or another window moves them there, or
copies them to another file system; Ctrl copies and Alt makes links. Drags
use Wayland drag and drop, so files can be dropped into other programs
too. On a compositor without it, drags between the file manager's own
windows are followed by hand.
