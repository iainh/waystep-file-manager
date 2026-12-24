//! A folder's window: its items as large icons, mini icons or a list, each
//! where it was left, as in BeOS's Tracker, drawn the NeXT way: the
//! items reach the window's edges, with the scroller on their left when
//! they overflow, and a status bar below with the path button, the item
//! count and the free space, beside the horizontal scroller.
//!
//! Icons can be moved anywhere in the window; those never moved flow in
//! the sort order around those that were. Dragging icons onto a folder or
//! another window moves them there (Ctrl copies, Alt links); clicking the
//! name of a selected icon renames it.

const std = @import("std");
const c = @import("c");
const toolkit = @import("toolkit");
const ui = toolkit.ui;
const pal = &@import("style.zig").palette;
const raster = toolkit.raster;
const font = toolkit.font;
const display = toolkit.client;
const app_mod = @import("app.zig");
const App = app_mod.App;
const Cmd = app_mod.Cmd;
const cmd = app_mod.cmd;
const folder_mod = @import("folder.zig");
const Folder = folder_mod.Folder;
const Entry = folder_mod.Entry;
const state_mod = @import("state.zig");
const View = state_mod.View;
const ops = @import("ops.zig");
const menu = toolkit.menu;
const mime_mod = @import("mime.zig");
const apps_mod = @import("apps.zig");
const panels = @import("panels.zig");
const grid_mod = @import("grid.zig");
const wrap = @import("wrap.zig");

const gpa = std.heap.c_allocator;
const Rect = ui.Rect;
const Rgb = ui.Color;

/// The well's colour: NeXT's light gray, a step lighter than the window.
const paper: Rgb = .{ .r = 0xfa, .g = 0xfa, .b = 0xfa };
const scroller_w = ui.scroller_width;
const margin = 6;
const drag_threshold = 4;
const double_click_ms = 400;
const rename_delay_ms = 600;
const reload_delay_ms = 120;
const typeahead_ms = 1000;
/// How long a drag rests on a folder before it springs open.
const spring_delay_ms = 700;
/// How long the right button held on an item waits before its menu opens
/// without a release.
const menu_hold_ms = 400;
/// The lines a large icon's name may take, as in Plasma's folder view.
const label_lines = 2;
/// The most room a thumbnail takes: wider than an icon, so a landscape
/// picture is not a sliver, and as high as icons' artwork, which leaves
/// `thumb_foot` pixels clear below it.
const thumb_w = 64;
const thumb_h = 44;
const thumb_foot = 4;

/// How a view lays out an item.
const Metrics = struct {
    cell_w: i32,
    cell_h: i32,
    icon: i32,
};

/// A shown entry and where it is, in content coordinates.
const Slot = struct { entry: usize, x: i32, y: i32 };

const Press = struct {
    x: i32,
    y: i32,
    /// The item pressed, as an index into `slots`.
    slot: ?usize,
    /// The item was selected before the press, alone.
    was_sole: bool = false,
    on_label: bool = false,
    mods: display.Mods,
    dragged: bool = false,
    /// The right button, on an item: a drag asks where it drops, and
    /// otherwise the item's menu opens on release or after a hold.
    secondary: bool = false,
};

const Band = struct {
    x0: i32,
    y0: i32,
    x1: i32,
    y1: i32,
    /// The selection when the band started, by entry index, for Ctrl and
    /// Shift bands that add to it.
    base: []bool,
};

const ScrollDrag = struct {
    vertical: bool,
    /// The pointer's offset into the knob.
    grab: i32,
};

/// A scroller arrow held down, drawn pushed in until the button is released.
const HeldArrow = struct {
    vertical: bool,
    arrow: ui.ScrollerArrow,
};

const Rename = struct {
    name: [:0]u8,
    field: ui.TextField,
};

/// A list view column.
const Column = struct { title: []const u8, key: folder_mod.SortKey, width: i32 };
/// The list's columns' titles, and their widths until set by hand; the
/// name's stretches to fill the window. A new window has room for them
/// and the vertical scroller.
const column_titles = [4][]const u8{ "Name", "Size", "Modified", "Kind" };
const column_widths = [4]i32{ 180 - scroller_w, 80, 150, 150 };
/// The narrowest a column can be dragged.
const min_column = 40;
/// How near a column title's edge the pointer grabs it.
const column_grab = 3;

/// A list column's edge being dragged, and where the column starts in
/// content coordinates.
const ColumnDrag = struct { index: usize, left: i32 };

pub const FolderWindow = struct {
    app: *App,
    folder: *Folder,
    surface: *display.Surface,
    state: state_mod.State,
    sort: folder_mod.Sort,
    width: i32,
    height: i32,
    scroll_x: i32 = 0,
    scroll_y: i32 = 0,

    /// The shown entries in sort order, where each is, and how far they
    /// reach.
    slots: std.ArrayList(Slot) = .empty,
    extent_w: i32 = 0,
    extent_h: i32 = 0,
    /// How far above or left of the origin moved icons reach.
    min_x: i32 = 0,
    min_y: i32 = 0,
    /// Each slot's icon and name, unselected, worked out when it first
    /// shows; and the slots found by the area they may cover, so painting
    /// and hit tests cost the items in view, not the whole folder.
    rects: std.ArrayList(?ItemRects) = .empty,
    index: ui.SpatialIndex = .empty,
    found: std.ArrayList(u32) = .empty,
    layout_dirty: bool = true,
    layout_width: i32 = 0,
    /// Whether the items overflow the well, and so show each scroller.
    vbar_shown: bool = false,
    hbar_shown: bool = false,

    mx: i32 = -1,
    my: i32 = -1,
    press: ?Press = null,
    last_click_time: u32 = 0,
    last_click_entry: ?usize = null,
    band: ?Band = null,
    scroll_drag: ?ScrollDrag = null,
    column_drag: ?ColumnDrag = null,
    /// The column title edge last clicked, to tell a double click.
    last_edge_click: ?struct { index: usize, time: u32 } = null,
    held_arrow: ?HeldArrow = null,
    /// The item a drag would drop into, by entry index, or the window
    /// itself (`drop_here`).
    drop_target: ?usize = null,
    drop_here: bool = false,
    /// The pointer while the window's own icons are dragged over it.
    ghost: ?[2]i32 = null,
    rename: ?Rename = null,
    rename_pending: ?[:0]u8 = null,
    /// The pointer is selecting text in the rename field.
    rename_drag: bool = false,
    path_menu_open: bool = false,
    typeahead: [64]u8 = undefined,
    typeahead_len: usize = 0,
    typeahead_ms: i64 = 0,
    /// The free space on the folder's file system.
    free: ?u64 = null,

    timer_fd: i32,
    reload_at: ?i64 = null,
    rename_at: ?i64 = null,
    /// The folder a drag rests on, by entry index, and when it springs
    /// open.
    spring_entry: ?usize = null,
    spring_at: ?i64 = null,
    /// When a right press held on an item opens its menu.
    menu_at: ?i64 = null,

    pub fn create(app: *App, path: []const u8) !*FolderWindow {
        const disks = std.mem.eql(u8, path, Folder.disks_path);
        const f = if (disks) try Folder.openDisks(app.home, app.trash_files, &app.udisks) else try Folder.open(path);
        errdefer f.close();
        const w = try gpa.create(FolderWindow);
        errdefer gpa.destroy(w);
        var st = app.states.load(path);
        f.show_hidden = st.hidden;
        f.typeAll(&app.db);
        // The Disks window holds two rows of four.
        const view_default: [2]i32 = if (disks) .{ 420, 230 } else .{ 560, 380 };
        const width = if (st.width >= 200) st.width else view_default[0];
        const height = if (st.height >= 120) st.height else view_default[1];
        w.* = .{
            .app = app,
            .folder = f,
            .surface = undefined,
            .state = st,
            .sort = .{ .key = st.sort, .descending = st.descending },
            .width = width,
            .height = height,
            .timer_fd = c.timerfd_create(c.CLOCK_MONOTONIC, c.TFD_CLOEXEC | c.TFD_NONBLOCK),
        };
        var tb: [256]u8 = undefined;
        w.surface = app.disp.window(.{
            .ctx = w,
            .paint = paint,
            .input = input,
            .close = onClose,
            .resized = onResized,
            .dnd = onDnd,
        }, w.title(&tb), "waystep-file-manager", width, height) catch |e| {
            st.deinit();
            return e;
        };
        w.surface.setMinSize(240, 150);
        w.applyPlaces();
        if (f.fd >= 0) {
            if (disks) app.disp.watchEvents(f.fd, c.POLLPRI, w, onFolderEvent) else app.disp.watch(f.fd, w, onFolderEvent);
        }
        app.disp.watch(w.timer_fd, w, onTimer);
        w.measureFree();
        return w;
    }

    /// Shows the folder's name again, after it was renamed or moved.
    pub fn retitle(w: *FolderWindow) void {
        var tb: [256]u8 = undefined;
        w.surface.setTitle(w.title(&tb));
        w.measureFree();
        w.surface.redraw();
    }

    fn title(w: *const FolderWindow, buf: []u8) []const u8 {
        const f = w.folder;
        if (f.disks) return "Disks";
        if (std.mem.eql(u8, f.path, w.app.trash_files)) return "Trash";
        if (std.mem.eql(u8, f.path, "/")) return "File System";
        _ = buf;
        return std.fs.path.basename(f.path);
    }

    pub fn isTrash(w: *const FolderWindow) bool {
        return std.mem.eql(u8, w.folder.path, w.app.trash_files);
    }

    /// Saves the window's state and closes it.
    pub fn close(w: *FolderWindow) void {
        const app = w.app;
        if (w.rename != null) w.commitRename();
        w.saveState();
        if (app.menus.target) |t| if (t.ctx == @as(*anyopaque, w)) app.menus.close();
        if (w.folder.fd >= 0) app.disp.unwatch(w.folder.fd);
        app.disp.unwatch(w.timer_fd);
        _ = c.close(w.timer_fd);
        if (w.band) |b| gpa.free(b.base);
        if (w.rename_pending) |n| gpa.free(n);
        w.folder.close();
        if (app.disp.alive(w.surface)) w.surface.destroy();
        w.state.deinit();
        w.slots.deinit(gpa);
        w.rects.deinit(gpa);
        w.index.deinit(gpa);
        w.found.deinit(gpa);
        app.windowClosed(w);
        gpa.destroy(w);
    }

    fn onClose(ctx: *anyopaque) void {
        const w: *FolderWindow = @ptrCast(@alignCast(ctx));
        w.close();
    }

    /// Closes the window once the event being handled is done.
    pub fn closeLater(w: *FolderWindow) void {
        w.app.disp.closeLater(w.surface);
    }

    fn saveState(w: *FolderWindow) void {
        w.state.width = w.width;
        w.state.height = w.height;
        w.state.sort = w.sort.key;
        w.state.descending = w.sort.descending;
        w.state.hidden = w.folder.show_hidden;
        if (w.folder.err == null) {
            var keep: std.StringHashMapUnmanaged(void) = .empty;
            defer keep.deinit(gpa);
            for (w.folder.entries.items) |e| keep.put(gpa, e.name, {}) catch {};
            w.state.prune(&keep);
        }
        w.app.states.save(w.folder.path, &w.state);
    }

    fn onResized(ctx: *anyopaque, width: i32, height: i32) void {
        const w: *FolderWindow = @ptrCast(@alignCast(ctx));
        if (width == w.width and height == w.height) return;
        w.width = width;
        w.height = height;
        w.layout_dirty = true;
        w.surface.redraw();
    }

    // ---- the folder's contents ----

    /// Places saved for the current view, given to entries that have none.
    fn applyPlaces(w: *FolderWindow) void {
        if (w.state.view == .list) return;
        const places = w.state.places(w.state.view);
        for (w.folder.entries.items) |*e| {
            if (e.pos != null) continue;
            if (places.get(e.name)) |p| e.pos = .{ p.x, p.y };
        }
    }

    fn onFolderEvent(ctx: *anyopaque, _: i32) void {
        const w: *FolderWindow = @ptrCast(@alignCast(ctx));
        if (!w.folder.changed()) return;
        // A file being written changes many times: read the folder once
        // the changes pause.
        if (w.reload_at == null) {
            w.reload_at = ops.monotonicMs() + reload_delay_ms;
            w.armTimer();
        }
    }

    /// Reads the folder again now.
    pub fn reloadNow(w: *FolderWindow) void {
        w.reload_at = null;
        if (!w.folder.exists() and !w.app.followMoved(w)) {
            // The folder went away (deleted, put in the Trash, or its
            // volume unmounted).
            w.closeLater();
            return;
        }
        w.folder.reload();
        w.folder.typeAll(&w.app.db);
        // A .directory file may have changed an icon.
        w.app.forgetFolderIcons();
        w.applyPlaces();
        w.drop_target = null;
        w.aimSpring(null);
        w.layout_dirty = true;
        w.measureFree();
        w.surface.redraw();
    }

    fn measureFree(w: *FolderWindow) void {
        w.free = null;
        if (w.folder.disks) return;
        var st: c.struct_statvfs = undefined;
        if (c.statvfs(w.folder.path.ptr, &st) == 0) w.free = @as(u64, st.f_bavail) * st.f_frsize;
    }

    /// Selects the items at `paths` (in this folder) once it is read
    /// again, as after a copy into it.
    pub fn selectAfterReload(w: *FolderWindow, paths: []const [:0]u8) void {
        w.reloadNow();
        if (paths.len == 0) return;
        w.folder.selectNone();
        for (paths) |p| {
            if (!std.mem.eql(u8, std.fs.path.dirname(p) orelse "", w.folder.path)) continue;
            if (w.folder.find(std.fs.path.basename(p))) |e| e.selected = true;
        }
        w.layoutIfNeeded();
        w.revealSelection();
        w.surface.redraw();
    }

    pub fn selectOnlyName(w: *FolderWindow, name: []const u8) void {
        w.folder.selectNone();
        if (w.folder.find(name)) |e| e.selected = true;
        w.layoutIfNeeded();
        w.revealSelection();
        w.surface.redraw();
    }

    /// The Select panel's choice: selects the shown items whose names
    /// match, or those that do not when `invert`.
    pub fn selectMatching(w: *FolderWindow, how: folder_mod.Match, pattern: []const u8, fold: bool, invert: bool) void {
        w.layoutIfNeeded();
        for (w.slots.items) |s| {
            const e = &w.folder.entries.items[s.entry];
            e.selected = folder_mod.nameMatches(how, pattern, e.name, fold) != invert;
        }
        w.revealSelection();
        w.surface.redraw();
    }

    // ---- timers ----

    fn armTimer(w: *FolderWindow) void {
        var next: ?i64 = null;
        for ([_]?i64{ w.reload_at, w.rename_at, w.spring_at, w.menu_at }) |t| if (t) |v| {
            next = if (next) |n| @min(n, v) else v;
        };
        var spec = std.mem.zeroes(c.struct_itimerspec);
        if (next) |n| {
            const ms = @max(1, n - ops.monotonicMs());
            spec.it_value.tv_sec = @intCast(@divTrunc(ms, 1000));
            spec.it_value.tv_nsec = @intCast(@rem(ms, 1000) * 1_000_000);
        }
        _ = c.timerfd_settime(w.timer_fd, 0, &spec, null);
    }

    fn onTimer(ctx: *anyopaque, fd: i32) void {
        const w: *FolderWindow = @ptrCast(@alignCast(ctx));
        var n: u64 = 0;
        _ = c.read(fd, &n, 8);
        const now = ops.monotonicMs();
        if (w.reload_at) |t| if (t <= now) w.reloadNow();
        if (w.rename_at) |t| if (t <= now) {
            w.rename_at = null;
            if (w.rename_pending) |name| {
                w.rename_pending = null;
                defer gpa.free(name);
                w.startRename(name);
            }
        };
        if (w.spring_at) |t| if (t <= now) {
            w.spring_at = null;
            if (w.spring_entry) |i| {
                var pb: [std.fs.max_path_bytes]u8 = undefined;
                w.app.springOpen(w.folder.entries.items[i].path(w.folder, &pb));
            }
        };
        if (w.menu_at) |t| if (t <= now) {
            w.menu_at = null;
            if (w.press) |p| if (p.secondary and !p.dragged) {
                w.press = null;
                w.itemMenu(p.x, p.y);
            };
        };
        w.armTimer();
    }

    // ---- layout ----

    fn metrics(w: *const FolderWindow) Metrics {
        const fh: i32 = @intCast(w.app.style.normal().height);
        return switch (w.state.view) {
            .icons => .{ .cell_w = 100, .cell_h = 48 + 8 + fh * label_lines + 8, .icon = 48 },
            .mini => .{ .cell_w = 190, .cell_h = @max(22, fh + 6), .icon = 16 },
            .list => .{ .cell_w = 0, .cell_h = @max(20, fh + 5), .icon = 16 },
        };
    }

    const Geometry = struct {
        /// The content area, reaching the window's edges, and inside it the
        /// part that scrolls.
        well: Rect,
        viewport: Rect,
        /// The list's column titles.
        header: ?Rect,
        /// The scrollers, when the items overflow the well.
        vbar: ?Rect,
        status: Rect,
        path_button: Rect,
        hbar: ?Rect,
    };

    fn geometry(w: *const FolderWindow) Geometry {
        const fh: i32 = @intCast(w.app.style.small_font.height);
        const status_h = @max(scroller_w + 6, fh + 10);
        const W = w.width;
        const H = w.height;
        // Without the scroller, the well takes its place.
        const left: i32 = if (w.vbar_shown) scroller_w else 0;
        const well: Rect = .{ .x = left, .y = 0, .w = W - left, .h = H - status_h };
        var vp = well;
        var header: ?Rect = null;
        if (w.state.view == .list) {
            const hh: i32 = @as(i32, @intCast(w.app.style.normal().height)) + 6;
            header = .{ .x = vp.x, .y = vp.y, .w = vp.w, .h = hh };
            vp.y += hh;
            vp.h -= hh;
        }
        const sy = H - status_h;
        const hbar_w = @max(80, @divTrunc(W, 3));
        return .{
            .well = well,
            .viewport = vp,
            .header = header,
            .vbar = if (w.vbar_shown) .{ .x = 0, .y = 0, .w = scroller_w, .h = well.h } else null,
            .status = .{ .x = 0, .y = sy, .w = W, .h = status_h },
            .path_button = .{ .x = 3, .y = sy + 3, .w = scroller_w + 18, .h = status_h - 6 },
            .hbar = if (w.hbar_shown) .{ .x = W - hbar_w - 3, .y = sy + 3 + @divTrunc(status_h - 6 - scroller_w, 2), .w = hbar_w, .h = scroller_w } else null,
        };
    }

    fn columns(w: *const FolderWindow, vp_w: i32) [4]Column {
        var cols: [4]Column = undefined;
        var rest: i32 = 0;
        for (&cols, 0..) |*col, i| {
            const set = w.state.columns[i];
            col.* = .{ .title = column_titles[i], .key = @fromBackingInt(@intCast(i)), .width = if (set > 0) set else column_widths[i] };
            if (i > 0) rest += col.width;
        }
        if (w.state.columns[0] == 0) cols[0].width = @max(column_widths[0], vp_w - rest);
        // The last column takes what space the others leave.
        const total = cols[0].width + rest;
        if (total < vp_w) cols[3].width += vp_w - total;
        return cols;
    }

    /// The column whose title's right edge is at (x, y), in the header.
    fn columnEdge(w: *const FolderWindow, h: Rect, x: i32, y: i32) ?ColumnDrag {
        if (!h.contains(.{ .x = x, .y = y })) return null;
        var left: i32 = 0;
        for (w.columns(w.geometry().viewport.w), 0..) |col, i| {
            const edge = h.x - w.scroll_x + left + col.width;
            if (@abs(x - edge) <= column_grab) return .{ .index = i, .left = left };
            left += col.width;
        }
        return null;
    }

    fn layoutIfNeeded(w: *FolderWindow) void {
        // Showing or hiding the vertical scroller changes the width laid
        // out, so lay out again. A narrower well never needs fewer rows,
        // so this settles by the second pass.
        for (0..3) |_| {
            const g = w.geometry();
            if (!w.layout_dirty and w.layout_width == g.viewport.w) return;
            w.layout(g.viewport);
        }
    }

    /// Sorts the shown entries and gives each a place: its own when it was
    /// moved, else the next free cell.
    fn layout(w: *FolderWindow, vp: Rect) void {
        w.layout_dirty = false;
        w.layout_width = vp.w;
        const f = w.folder;
        var order: std.ArrayList(usize) = .empty;
        defer order.deinit(gpa);
        for (f.entries.items, 0..) |*e, i| if (f.shown(e)) order.append(gpa, i) catch {};
        // The Disks window keeps its own order: Home, the file system,
        // volumes, the Trash.
        if (!f.disks) {
            const Ctx = struct { sort: folder_mod.Sort, entries: []Entry };
            std.mem.sort(usize, order.items, Ctx{ .sort = w.sort, .entries = f.entries.items }, struct {
                fn less(x: Ctx, a: usize, b: usize) bool {
                    return x.sort.less(&x.entries[a], &x.entries[b]);
                }
            }.less);
        }
        w.slots.clearRetainingCapacity();
        const m = w.metrics();
        if (w.state.view == .list) {
            for (order.items, 0..) |i, n| w.slots.append(gpa, .{ .entry = i, .x = 0, .y = @as(i32, @intCast(n)) * m.cell_h }) catch {};
            const cols = w.columns(vp.w);
            var tw: i32 = 0;
            for (cols) |col| tw += col.width;
            w.extent_w = tw;
            w.extent_h = @as(i32, @intCast(order.items.len)) * m.cell_h;
            w.indexSlots(vp);
            w.clampScroll();
            return;
        }
        // The cells placed icons cover; the rest fill the free ones in order.
        var gr = w.grid();
        defer gr.deinit();
        for (order.items) |i| if (f.entries.items[i].pos) |p| gr.takeItem(p[0], p[1]);
        var next: grid_mod.Cell = .{ .col = 0, .row = 0 };
        var ew: i32 = 0;
        var eh: i32 = 0;
        for (order.items) |i| {
            const e = &f.entries.items[i];
            var x: i32 = undefined;
            var y: i32 = undefined;
            if (e.pos) |p| {
                x = p[0];
                y = p[1];
            } else {
                next = gr.firstFree(next);
                gr.take(next);
                x, y = gr.at(next);
            }
            w.slots.append(gpa, .{ .entry = i, .x = x, .y = y }) catch {};
            ew = @max(ew, x + m.cell_w + margin);
            eh = @max(eh, y + m.cell_h + margin);
        }
        w.extent_w = ew;
        w.extent_h = eh;
        w.indexSlots(vp);
        w.clampScroll();
    }

    /// Forgets the slots' rects and indexes where each may reach, laid
    /// out in `vp`: its cell, and in the icon view the lines its name
    /// may take below the icon.
    fn indexSlots(w: *FolderWindow, vp: Rect) void {
        const m = w.metrics();
        const fh: i32 = @intCast(w.app.style.normal().height);
        w.rects.clearRetainingCapacity();
        w.rects.appendNTimes(gpa, null, w.slots.items.len) catch w.rects.clearRetainingCapacity();
        w.min_x = 0;
        w.min_y = 0;
        w.index.deinit(gpa);
        w.index = .empty;
        const bounds = gpa.alloc(Rect, w.slots.items.len) catch return;
        defer gpa.free(bounds);
        for (w.slots.items, bounds) |s, *b| {
            b.* = switch (w.state.view) {
                .list => .{ .x = 0, .y = s.y, .w = @max(w.extent_w, vp.w), .h = m.cell_h },
                .icons => .{ .x = s.x, .y = s.y, .w = m.cell_w, .h = @max(m.cell_h, 4 + m.icon + 3 + label_lines * fh + 2) },
                .mini => .{ .x = s.x, .y = s.y, .w = m.cell_w, .h = m.cell_h },
            };
            if (w.state.view != .list) {
                w.min_x = @min(w.min_x, s.x - margin);
                w.min_y = @min(w.min_y, s.y - margin);
            }
        }
        w.index = ui.SpatialIndex.build(gpa, bounds, 2 * @max(m.cell_w, 64), 2 * m.cell_h) catch .empty;
    }

    /// A slot's rects, as `itemRects` gives them with its name cut short.
    fn cachedRects(w: *FolderWindow, slot: usize) ItemRects {
        if (slot >= w.rects.items.len) return w.itemRects(w.slots.items[slot], false);
        const r = &w.rects.items[slot];
        if (r.* == null) r.* = w.itemRects(w.slots.items[slot], false);
        return r.*.?;
    }

    /// The slots that may show in `area` (content coordinates), in order
    /// in `found`: those whose cells meet it, and those whose names, when
    /// selected and shown whole, may reach into it.
    fn slotsIn(w: *FolderWindow, area: Rect) []const u32 {
        w.found.clearRetainingCapacity();
        // A selected name may run beyond its cell: a mini icon's to the
        // right, a large icon's down.
        const m = w.metrics();
        const fh: i32 = @intCast(w.app.style.normal().height);
        const left = if (w.state.view == .mini) 3 * m.cell_w else 0;
        const up = if (w.state.view == .icons) wrap.max_lines * fh else 0;
        const q: Rect = .{ .x = area.x - left, .y = area.y - up, .w = area.w + left, .h = area.h + up };
        if (w.index.rects.len != w.slots.items.len) {
            // Not indexed (out of memory): every slot.
            for (0..w.slots.items.len) |i| w.found.append(gpa, @intCast(i)) catch break;
        } else w.index.query(gpa, q, &w.found) catch {};
        return w.found.items;
    }

    /// The cells of the icon views, as wide as the window last laid out.
    fn grid(w: *const FolderWindow) grid_mod.Grid {
        const m = w.metrics();
        return .{ .cell_w = m.cell_w, .cell_h = m.cell_h, .margin = margin, .cols = @max(1, @divTrunc(w.layout_width - margin, m.cell_w)), .gpa = gpa };
    }

    /// With Keep Aligned, snaps icons moved by hand (`moved`, by where each
    /// was let go) to the cell nearest each, as Nautilus and Plasma do. An
    /// icon whose cell another holds takes the next free cell in reading
    /// order; cells the moved icons leave are free.
    fn snap(w: *FolderWindow, moved: []Slot) void {
        if (!w.state.aligned) return;
        const moving = gpa.alloc(bool, w.folder.entries.items.len) catch return;
        defer gpa.free(moving);
        @memset(moving, false);
        for (moved) |s| moving[s.entry] = true;
        var gr = w.grid();
        defer gr.deinit();
        for (w.slots.items) |s| if (!moving[s.entry]) gr.takeItem(s.x, s.y);
        for (moved) |*s| {
            const cell = gr.firstFree(gr.nearest(s.x, s.y));
            gr.take(cell);
            s.x, s.y = gr.at(cell);
        }
    }

    /// Puts icons moved by hand where they snap to, and keeps every other
    /// icon where it is now, so they no longer flow into the cells the moved
    /// ones left: Nautilus freezes a desktop's icons the same way.
    fn settle(w: *FolderWindow, moved: []Slot) void {
        w.snap(moved);
        const to = gpa.alloc(?[2]i32, w.folder.entries.items.len) catch return;
        defer gpa.free(to);
        @memset(to, null);
        for (moved) |s| to[s.entry] = .{ s.x, s.y };
        for (w.slots.items) |s| {
            const e = &w.folder.entries.items[s.entry];
            const p = to[s.entry] orelse [2]i32{ s.x, s.y };
            e.pos = p;
            w.state.setPlace(w.state.view, e.name, .{ .x = p[0], .y = p[1] });
        }
        w.layout_dirty = true;
    }

    /// The selected icons moved by (dx, dy), where they would snap to.
    fn dragged(w: *FolderWindow, dx: i32, dy: i32) std.ArrayList(Slot) {
        w.layoutIfNeeded();
        var moved: std.ArrayList(Slot) = .empty;
        for (w.slots.items) |s| if (w.folder.entries.items[s.entry].selected)
            moved.append(gpa, .{ .entry = s.entry, .x = s.x + dx, .y = s.y + dy }) catch {};
        w.snap(moved.items);
        return moved;
    }

    /// Snaps every icon to the grid when Keep Aligned is turned on, as
    /// Nautilus's align_icons does: in reading order of the cells nearest
    /// them, each takes its cell or the next free one.
    fn alignIcons(w: *FolderWindow) void {
        if (w.state.view == .list) return;
        w.layoutIfNeeded();
        var moved = std.ArrayList(Slot).initCapacity(gpa, w.slots.items.len) catch return;
        defer moved.deinit(gpa);
        moved.appendSliceAssumeCapacity(w.slots.items);
        var gr = w.grid();
        defer gr.deinit();
        std.mem.sort(Slot, moved.items, &gr, struct {
            fn less(g: *const grid_mod.Grid, a: Slot, b: Slot) bool {
                const ca = g.nearest(a.x, a.y);
                const cb = g.nearest(b.x, b.y);
                if (ca.row != cb.row) return ca.row < cb.row;
                if (ca.col != cb.col) return ca.col < cb.col;
                if (a.y != b.y) return a.y < b.y;
                return a.x < b.x;
            }
        }.less);
        w.settle(moved.items);
    }

    /// Shows the scrollers the items need, and keeps the scroll within them.
    fn clampScroll(w: *FolderWindow) void {
        const min_x = w.minScroll(false);
        const min_y = w.minScroll(true);
        // The well's height does not depend on either scroller; its width
        // depends on the vertical one.
        w.vbar_shown = w.extent_h - min_y > w.geometry().viewport.h;
        const g = w.geometry();
        w.hbar_shown = w.extent_w - min_x > g.viewport.w;
        w.scroll_x = std.math.clamp(w.scroll_x, min_x, @max(min_x, w.extent_w - g.viewport.w));
        w.scroll_y = std.math.clamp(w.scroll_y, min_y, @max(min_y, w.extent_h - g.viewport.h));
    }

    /// Where a slot's icon and name are, in content coordinates.
    const ItemRects = struct { icon: Rect, label: Rect, row: Rect };

    const Measure = struct {
        f: *ui.Font,
        pub fn width(m: Measure, s: []const u8) i32 {
            return ui.textWidth(m.f, s);
        }
    };

    /// A large icon's name, wrapped as Dolphin wraps it onto the lines its
    /// cell has room for, or shown `whole`.
    fn nameLines(w: *const FolderWindow, name: []const u8, whole: bool) wrap.Label {
        return wrap.wrap(Measure{ .f = w.app.style.normal() }, name, w.metrics().cell_w - 6, if (whole) wrap.max_lines else label_lines);
    }

    /// Whether an entry's name shows whole, over its neighbours: when it
    /// alone is selected, as several would lie over each other.
    fn showsWhole(w: *const FolderWindow, e: *const Entry) bool {
        return e.selected and w.folder.selectedCount() == 1;
    }

    fn itemRects(w: *const FolderWindow, s: Slot, whole: bool) ItemRects {
        const m = w.metrics();
        const fnt = w.app.style.normal();
        const fh: i32 = @intCast(fnt.height);
        const name = w.folder.entries.items[s.entry].name;
        const tw = ui.textWidth(fnt, name);
        switch (w.state.view) {
            .icons => {
                const icon: Rect = .{ .x = s.x + @divTrunc(m.cell_w - m.icon, 2), .y = s.y + 4, .w = m.icon, .h = m.icon };
                const lab = w.nameLines(name, whole);
                const lw = lab.width(Measure{ .f = fnt });
                const lh = @as(i32, @intCast(lab.n)) * fh;
                const label: Rect = .{ .x = s.x + @divTrunc(m.cell_w - lw, 2) - 2, .y = s.y + 4 + m.icon + 3, .w = lw + 4, .h = lh + 2 };
                return .{ .icon = icon, .label = label, .row = .{ .x = s.x, .y = s.y, .w = m.cell_w, .h = m.cell_h } };
            },
            .mini => {
                const icon: Rect = .{ .x = s.x + 2, .y = s.y + @divTrunc(m.cell_h - m.icon, 2), .w = m.icon, .h = m.icon };
                const lw = @min(tw, if (whole) m.cell_w * 3 else m.cell_w - m.icon - 10);
                const label: Rect = .{ .x = s.x + m.icon + 4, .y = s.y + @divTrunc(m.cell_h - fh - 2, 2), .w = lw + 4, .h = fh + 2 };
                return .{ .icon = icon, .label = label, .row = .{ .x = s.x, .y = s.y, .w = m.cell_w, .h = m.cell_h } };
            },
            .list => {
                const row: Rect = .{ .x = 0, .y = s.y, .w = @max(w.extent_w, w.geometry().viewport.w), .h = m.cell_h };
                const icon: Rect = .{ .x = 4, .y = s.y + @divTrunc(m.cell_h - m.icon, 2), .w = m.icon, .h = m.icon };
                const label: Rect = .{ .x = 4 + m.icon + 4, .y = s.y + @divTrunc(m.cell_h - fh - 2, 2), .w = @min(tw + 4, w.columns(w.geometry().viewport.w)[0].width - m.icon - 12), .h = fh + 2 };
                return .{ .icon = icon, .label = label, .row = row };
            },
        }
    }

    const Hit = struct { slot: usize, on_label: bool };

    /// The item at content point (x, y): the topmost, as drawn last, the
    /// selected ones above the rest.
    fn hitAt(w: *FolderWindow, x: i32, y: i32) ?Hit {
        const near = w.slotsIn(.{ .x = x, .y = y, .w = 1, .h = 1 });
        for ([_]bool{ true, false }) |selected_pass| {
            var k = near.len;
            while (k > 0) {
                k -= 1;
                const i: usize = near[k];
                const s = w.slots.items[i];
                const e = &w.folder.entries.items[s.entry];
                if (e.selected != selected_pass) continue;
                const r = if (w.showsWhole(e)) w.itemRects(s, true) else w.cachedRects(i);
                if (w.state.view == .list) {
                    if (r.row.contains(.{ .x = x, .y = y })) return .{ .slot = i, .on_label = r.label.contains(.{ .x = x, .y = y }) };
                    continue;
                }
                if (r.label.contains(.{ .x = x, .y = y })) return .{ .slot = i, .on_label = true };
                if (w.imageRect(e, r.icon).contains(.{ .x = x, .y = y })) return .{ .slot = i, .on_label = false };
            }
        }
        return null;
    }

    fn toContent(w: *const FolderWindow, g: Geometry, x: i32, y: i32) [2]i32 {
        return .{ x - g.viewport.x + w.scroll_x, y - g.viewport.y + w.scroll_y };
    }

    fn slotOf(w: *const FolderWindow, entry: usize) ?usize {
        for (w.slots.items, 0..) |s, i| if (s.entry == entry) return i;
        return null;
    }

    /// Scrolls so the slot is in view.
    fn reveal(w: *FolderWindow, slot: usize) void {
        const g = w.geometry();
        const s = w.slots.items[slot];
        const r = w.itemRects(s, false).row;
        const pad: i32 = if (w.state.view == .list) 0 else margin;
        if (r.y < w.scroll_y) w.scroll_y = r.y - pad;
        if (r.y + r.h > w.scroll_y + g.viewport.h) w.scroll_y = r.y + r.h - g.viewport.h + pad;
        if (w.state.view != .list) {
            if (r.x < w.scroll_x) w.scroll_x = r.x - margin;
            if (r.x + r.w > w.scroll_x + g.viewport.w) w.scroll_x = r.x + r.w - g.viewport.w + margin;
        }
        w.clampScroll();
    }

    fn revealSelection(w: *FolderWindow) void {
        for (w.slots.items, 0..) |s, i| if (w.folder.entries.items[s.entry].selected) return w.reveal(i);
    }

    // ---- painting ----

    fn paint(ctx: *anyopaque, frame: *ui.Paint) ?ui.Rect {
        const w: *FolderWindow = @ptrCast(@alignCast(ctx));
        if (@as(i32, @intCast(frame.width)) != w.width or @as(i32, @intCast(frame.height)) != w.height) {
            w.width = @as(i32, @intCast(frame.width));
            w.height = @as(i32, @intCast(frame.height));
            w.layout_dirty = true;
        }
        w.layoutIfNeeded();
        w.clampScroll();
        const g = w.geometry();
        const cv = frame.canvas();
        cv.fill(.{ .x = 0, .y = 0, .w = @as(i32, @intCast(frame.width)), .h = @as(i32, @intCast(frame.height)) }, pal.gray);
        cv.fill(.{ .x = g.well.x, .y = g.well.y, .w = g.well.w, .h = g.well.h }, paper);
        w.paintItems(frame, g);
        if (g.header) |h| w.paintHeader(frame, h);
        const vp = g.viewport;
        if (g.vbar) |r| ui.paintScroller(cv, pal, r, .vertical, w.scroll_y - w.minScroll(true), vp.h, w.extent_h - w.minScroll(true), w.heldArrow(true));
        w.paintStatus(frame, g);
        if (w.rename) |*r| {
            const fr = w.renameRect(g, false);
            r.field.rect = fr;
            ui.look.textField(cv, pal, &r.field, .{ .focused = true });
        }
        return null;
    }

    /// How far above or left of the origin moved icons reach, so they
    /// can be scrolled to. The list's rows start at the origin.
    fn minScroll(w: *const FolderWindow, vertical: bool) i32 {
        return if (vertical) w.min_y else w.min_x;
    }

    /// The image an entry shows: its thumbnail when it is a picture shown
    /// large, else its icon.
    fn imageFor(w: *FolderWindow, e: *const Entry, px: u32) struct { img: *raster.Image, thumb: bool } {
        if (w.thumbOf(e)) |t| return .{ .img = t, .thumb = true };
        return .{ .img = w.app.iconFor(w.folder, e, px), .thumb = false };
    }

    /// The thumbnail an entry shows, when it is a picture shown large and
    /// its thumbnail has been made.
    fn thumbOf(w: *FolderWindow, e: *const Entry) ?*raster.Image {
        if (w.state.view != .icons or w.folder.disks or e.kind != .file) return null;
        const m = e.mime orelse return null;
        if (!std.mem.startsWith(u8, m, "image/") or e.size == 0 or e.size >= 64 << 20) return null;
        var pb: [std.fs.max_path_bytes]u8 = undefined;
        return w.app.thumbFor(w.folder.pathOf(e.name, &pb), e.mtime);
    }

    /// Where a thumbnail goes in an item's icon rect: its own shape,
    /// standing where the icons beside it stand.
    fn thumbRect(img: *const raster.Image, icon: Rect) Rect {
        const iw: i32 = @intCast(img.width);
        const ih: i32 = @intCast(img.height);
        var dw: i32 = thumb_w;
        var dh: i32 = @max(1, @divTrunc(thumb_w * ih, iw));
        if (dh > thumb_h) {
            dh = thumb_h;
            dw = @max(1, @divTrunc(thumb_h * iw, ih));
        }
        return .{ .x = icon.x + @divTrunc(icon.w - dw, 2), .y = icon.y + icon.h - thumb_foot - dh, .w = dw, .h = dh };
    }

    /// An entry's icon rect, widened to its thumbnail when that is wider.
    fn imageRect(w: *FolderWindow, e: *const Entry, icon: Rect) Rect {
        const t = thumbRect(w.thumbOf(e) orelse return icon, icon);
        const x = @min(icon.x, t.x);
        return .{ .x = x, .y = icon.y, .w = @max(icon.x + icon.w, t.x + t.w) - x, .h = icon.h };
    }

    fn paintItems(w: *FolderWindow, frame: *ui.Paint, g: Geometry) void {
        const app = w.app;
        const vp = g.viewport;
        const cv = frame.canvas().clipped(vp.x, vp.y, vp.x + vp.w, vp.y + vp.h);
        const fnt = app.style.normal();
        const fh: i32 = @intCast(fnt.height);
        if (w.folder.err) |msg| {
            var mb: [300]u8 = undefined;
            const s = std.fmt.bufPrint(&mb, "This folder cannot be read: {s}.", .{msg}) catch "This folder cannot be read.";
            ui.paintText(cv, fnt, vp.x + 10, vp.y + 20, vp.w - 20, .center, pal.secondary, true, s);
            return;
        }
        const ox = vp.x - w.scroll_x;
        const oy = vp.y - w.scroll_y;
        const m = w.metrics();
        const px: u32 = @intFromFloat(@ceil(@as(f32, @floatFromInt(m.icon)) * frame.scale));
        const cols = w.columns(vp.w);
        const in_view = w.slotsIn(.{ .x = w.scroll_x, .y = w.scroll_y, .w = vp.w, .h = vp.h });
        // Selected icons last, so a whole name lies over its neighbours.
        for ([_]bool{ false, true }) |selected_pass| for (in_view) |si| {
            const s = w.slots.items[si];
            const e = &w.folder.entries.items[s.entry];
            if (e.selected != selected_pass) continue;
            // A name being renamed shows in its field, on one line.
            const renaming = if (w.rename) |rn| std.mem.eql(u8, rn.name, e.name) else false;
            const whole = w.showsWhole(e);
            const r = if (whole and !renaming) w.itemRects(s, true) else w.cachedRects(si);
            // Skip what is out of sight (a selected name may be wider).
            const reach = if (w.state.view == .list) 0 else m.cell_w;
            if (s.x + ox + r.row.w + reach < vp.x or s.x + ox - reach > vp.x + vp.w) continue;
            if (@max(r.row.y + r.row.h, r.label.y + r.label.h) + oy < vp.y or r.row.y + oy > vp.y + vp.h) continue;
            const is_target = w.drop_target == s.entry;
            const lit = e.selected or is_target;
            const lr: Rect = .{ .x = r.label.x + ox, .y = r.label.y + oy, .w = r.label.w, .h = r.label.h };
            const ir: Rect = .{ .x = r.icon.x + ox, .y = r.icon.y + oy, .w = r.icon.w, .h = r.icon.h };
            const lit_back = if (is_target) pal.dark_gray else pal.selection;
            if (w.state.view == .list and lit) {
                fillIn(frame.canvas(), vp, r.row.x + ox, r.row.y + oy, @max(r.row.w, vp.w + w.scroll_x), r.row.h, lit_back);
            } else if (lit) {
                // A box behind the icon and its name.
                const pr = w.imageRect(e, ir);
                const bx = @min(pr.x, lr.x) - 3;
                const by = @min(ir.y, lr.y) - 3;
                const bw = @max(pr.x + pr.w, lr.x + lr.w) + 3 - bx;
                const bh = @max(ir.y + ir.h, lr.y + lr.h) + 2 - by;
                fillIn(frame.canvas(), vp, bx, by, bw, bh, lit_back);
                const edge = if (is_target) pal.black else pal.selection_edge;
                fillIn(frame.canvas(), vp, bx, by, bw, 1, edge);
                fillIn(frame.canvas(), vp, bx, by + bh - 1, bw, 1, edge);
                fillIn(frame.canvas(), vp, bx, by, 1, bh, edge);
                fillIn(frame.canvas(), vp, bx + bw - 1, by, 1, bh, edge);
            }
            w.paintImage(frame, cv, e, px, m.icon, ir, is_target);
            // The name.
            if (!renaming) {
                var nb: [256]u8 = undefined;
                // Cut in the middle, as under a large icon, to keep the
                // extension in sight.
                const shown = if (ui.textWidth(fnt, e.name) <= lr.w - 4) e.name else wrap.elideMiddle(Measure{ .f = fnt }, e.name, lr.w - 4, &nb);
                const col = if (is_target) pal.white else if (e.cut) pal.dark_gray else pal.black;
                if (w.state.view == .icons) {
                    // Each line centred under the icon.
                    const lab = w.nameLines(e.name, whole);
                    for (0..lab.n) |i| {
                        const t = lab.line(i);
                        const tx = lr.x + 2 + @divTrunc(lr.w - 4 - ui.textWidth(fnt, t), 2);
                        cv.text(fnt, .{ .x = tx, .y = lr.y + 1 + @as(i32, @intCast(i)) * fh }, col, t);
                    }
                } else cv.text(fnt, .{ .x = lr.x + 2, .y = lr.y + 1 }, col, shown);
                if (e.isLink() and w.state.view == .list) {
                    // Links' names are underlined, as BeOS shows them.
                    const tw = ui.textWidth(fnt, shown);
                    fillIn(frame.canvas(), vp, lr.x + 2, lr.y + fh, tw, 1, col);
                }
            }
            if (w.state.view == .list) w.paintColumns(cv, e, cols, r.row.y + oy, m.cell_h, ox, is_target);
        };
        // Icons being moved within the window, faded where they would go.
        if (w.ghost) |gp| if (app.drag) |d| if (d.origin == w) {
            const cp = w.toContent(g, gp[0], gp[1]);
            var moved = w.dragged(cp[0] - d.press[0], cp[1] - d.press[1]);
            defer moved.deinit(gpa);
            for (moved.items) |s| {
                const e = &w.folder.entries.items[s.entry];
                const r = w.itemRects(s, false);
                const im = w.imageFor(e, px);
                const ir: Rect = .{ .x = r.icon.x + ox, .y = r.icon.y + oy, .w = r.icon.w, .h = r.icon.h };
                frame.drawImage(cv, app.shaded(im.img, false), if (im.thumb) thumbRect(im.img, ir) else ir);
            }
        };
        if (w.band) |b| {
            const x0 = @min(b.x0, b.x1) + ox;
            const y0 = @min(b.y0, b.y1) + oy;
            const bw = @max(b.x0, b.x1) + ox - x0;
            const bh = @max(b.y0, b.y1) + oy - y0;
            ui.look.selectionBand(cv, pal, .{ .x = x0, .y = y0, .w = bw + 1, .h = bh + 1 });
        }
        if (w.drop_here and w.drop_target == null and w.ghost == null) {
            // A drop would go into this folder: outline the well.
            fillIn(frame.canvas(), vp, vp.x, vp.y, vp.w, 2, pal.focus);
            fillIn(frame.canvas(), vp, vp.x, vp.y + vp.h - 2, vp.w, 2, pal.focus);
            fillIn(frame.canvas(), vp, vp.x, vp.y, 2, vp.h, pal.focus);
            fillIn(frame.canvas(), vp, vp.x + vp.w - 2, vp.y, 2, vp.h, pal.focus);
        }
    }

    fn paintImage(w: *FolderWindow, frame: *ui.Paint, cv: ui.Canvas, e: *const Entry, px: u32, size: i32, r: Rect, lit: bool) void {
        const app = w.app;
        const im = w.imageFor(e, px);
        var img = im.img;
        if (lit) img = app.shaded(img, true) else if (e.cut) img = app.shaded(img, false);
        if (im.thumb) {
            // Pictures keep their shape, in a thin frame.
            const t = thumbRect(img, r);
            const x = t.x;
            const y = t.y;
            const dw = t.w;
            const dh = t.h;
            frame.drawImage(cv, img, t);
            const k = cv.clip orelse return;
            const clip: Rect = .{ .x = k.x0, .y = k.y0, .w = k.x1 - k.x0, .h = k.y1 - k.y0 };
            const col = pal.dark_gray;
            fillIn(frame.canvas(), clip, x - 1, y - 1, dw + 2, 1, col);
            fillIn(frame.canvas(), clip, x - 1, y + dh, dw + 2, 1, col);
            fillIn(frame.canvas(), clip, x - 1, y, 1, dh, col);
            fillIn(frame.canvas(), clip, x + dw, y, 1, dh, col);
        } else frame.drawImage(cv, img, .{ .x = r.x, .y = r.y, .w = r.w, .h = r.h });
        if (e.isLink() and w.state.view != .list) {
            const es = @max(8, @divTrunc(size, 2));
            const epx: u32 = @intFromFloat(@ceil(@as(f32, @floatFromInt(es)) * frame.scale));
            if (app.icons.get("emblem-symbolic-link", epx)) |em| frame.drawImage(cv, em, .{ .x = r.x, .y = r.y + size - es, .w = es, .h = es });
        }
    }

    fn paintColumns(w: *FolderWindow, cv: ui.Canvas, e: *const Entry, cols: [4]Column, y: i32, h: i32, ox: i32, lit_target: bool) void {
        const fnt = w.app.style.normal();
        const fh: i32 = @intCast(fnt.height);
        const ty = y + @divTrunc(h - fh, 2);
        const col_rgb = if (lit_target) pal.white else pal.black;
        var x = ox + cols[0].width;
        for (cols[1..]) |col| {
            var buf: [256]u8 = undefined;
            const text = w.columnText(e, col.key, &buf);
            var fb: [256]u8 = undefined;
            const shown = ui.fit(fnt, text, col.width - 12, &fb);
            const tx = if (col.key == .size) x + col.width - 8 - ui.textWidth(fnt, shown) else x + 6;
            cv.text(fnt, .{ .x = tx, .y = ty }, col_rgb, shown);
            x += col.width;
        }
    }

    /// What an entry shows in a list column.
    fn columnText(w: *FolderWindow, e: *const Entry, key: folder_mod.SortKey, buf: []u8) []const u8 {
        return switch (key) {
            .name => e.name,
            .size => if (e.isDir() or w.folder.disks) "\u{2013}" else folder_mod.formatSize(buf, e.size),
            .modified => if (w.folder.disks) "" else folder_mod.formatDate(buf, e.mtime),
            .kind => w.kindOf(e),
        };
    }

    /// The entry's kind as people read it: "PNG image", "Folder".
    fn kindOf(w: *FolderWindow, e: *const Entry) []const u8 {
        if (w.folder.disks) return if (e.device != null or e.object != null) "Volume" else if (std.mem.eql(u8, e.name, "Trash")) "Trash" else "Folder";
        if (e.isDir()) return if (e.isLink()) "Link to folder" else "Folder";
        if (e.kind == .broken_link) return "Broken link";
        const m = e.mime orelse return "";
        return w.app.db.comment(w.app.io, m) orelse m;
    }

    fn paintHeader(w: *FolderWindow, frame: *ui.Paint, h: Rect) void {
        const cv = frame.canvas().clipped(h.x, h.y, h.x + h.w, h.y + h.h);
        const fnt = w.app.style.normal();
        const fh: i32 = @intCast(fnt.height);
        var x = h.x - w.scroll_x;
        for (w.columns(w.geometry().viewport.w)) |col| {
            const cw = col.width;
            if (x + cw > h.x and x < h.x + h.w) {
                // Cut off at the header's ends, its edges with it.
                const v = frame.canvas().view(.{ .x = @max(x, h.x), .y = h.y, .w = @min(x + cw, h.x + h.w) - @max(x, h.x), .h = h.h });
                ui.look.face(v, pal, .{ .x = x - @max(x, h.x), .y = 0, .w = cw, .h = h.h }, if (w.sort.key == col.key) .pushed else .normal, .vertical);
            }
            // Over its column's text: sizes are on the right, where the
            // sort order's arrow comes after the title.
            const sorted: i32 = if (w.sort.key == col.key) 12 else 0;
            const tx = if (col.key == .size) @max(x + 6, x + cw - 8 - sorted - ui.textWidth(fnt, col.title)) else x + 6;
            cv.text(fnt, .{ .x = tx, .y = h.y + @divTrunc(h.h - fh, 2) }, pal.black, col.title);
            if (w.sort.key == col.key) {
                // The sort order's arrow.
                const ax: f32 = @floatFromInt(x + cw - 14);
                const ay: f32 = @floatFromInt(h.y + @divTrunc(h.h, 2));
                const pts: [3][2]f32 = if (w.sort.descending) .{ .{ ax, ay - 3 }, .{ ax + 8, ay - 3 }, .{ ax + 4, ay + 3 } } else .{ .{ ax, ay + 3 }, .{ ax + 8, ay + 3 }, .{ ax + 4, ay - 3 } };
                cv.triangle(pts, pal.mark);
            }
            x += cw;
        }
    }

    fn paintStatus(w: *FolderWindow, frame: *ui.Paint, g: Geometry) void {
        const app = w.app;
        const cv = frame.canvas();
        const st = g.status;
        cv.gradient(.{ .x = st.x, .y = st.y, .w = st.w, .h = st.h }, .{ .r = 0xec, .g = 0xec, .b = 0xec }, pal.gray, .vertical);
        // A dark line parts it from the content, which reaches it.
        cv.fill(.{ .x = st.x, .y = st.y, .w = st.w, .h = 1 }, pal.dark_gray);
        cv.fill(.{ .x = st.x, .y = st.y + 1, .w = st.w, .h = 1 }, pal.white);
        // The path button: the folder's icon, opening its parents.
        const pb = g.path_button;
        const pushed = w.path_menu_open;
        ui.look.buttonFace(cv, pal, .{ .x = pb.x, .y = pb.y, .w = pb.w, .h = pb.h }, if (pushed) .pushed else .normal);
        const isz: i32 = 16;
        const px: u32 = @intFromFloat(@ceil(16 * frame.scale));
        const icon = if (w.folder.disks) (app.icons.get("drive-harddisk", px) orelse app.folderIcon("/", px)) else app.folderIcon(w.folder.path, px);
        frame.drawImage(cv, icon, .{ .x = pb.x + 4, .y = pb.y + @divTrunc(pb.h - isz, 2), .w = isz, .h = isz });
        const ax: f32 = @floatFromInt(pb.x + pb.w - 9);
        const ay: f32 = @floatFromInt(pb.y + @divTrunc(pb.h, 2));
        cv.triangle(.{ .{ ax - 3, ay - 2 }, .{ ax + 3, ay - 2 }, .{ ax, ay + 2 } }, pal.mark);
        // What the window holds.
        const sf = app.style.small_font;
        const fh: i32 = @intCast(sf.height);
        var buf: [200]u8 = undefined;
        const n = w.slots.items.len;
        const sel = w.folder.selectedCount();
        const noun = if (w.folder.disks) "disk" else "item";
        var text: []const u8 = if (sel > 0)
            std.fmt.bufPrint(&buf, "{d} of {d} {s}{s} selected", .{ sel, n, noun, if (n == 1) "" else "s" }) catch ""
        else
            std.fmt.bufPrint(&buf, "{d} {s}{s}", .{ n, noun, if (n == 1) "" else "s" }) catch "";
        var buf2: [240]u8 = undefined;
        if (w.free) |free| {
            var sb: [32]u8 = undefined;
            text = std.fmt.bufPrint(&buf2, "{s}, {s} free", .{ text, folder_mod.formatSize(&sb, free) }) catch text;
        }
        const tx = pb.x + pb.w + 8;
        var fb: [256]u8 = undefined;
        // Without the scroller, the text may reach the window's edge.
        const tx1 = if (g.hbar) |r| r.x - 6 else st.x + st.w - 6;
        const tcv = cv.clipped(tx, st.y, tx1, st.y + st.h);
        tcv.text(sf, .{ .x = tx, .y = st.y + @divTrunc(st.h - fh, 2) }, pal.black, ui.fit(sf, text, tx1 - tx, &fb));
        if (g.hbar) |r| ui.paintScroller(cv, pal, r, .horizontal, w.scroll_x - w.minScroll(false), g.viewport.w, w.extent_w - w.minScroll(false), w.heldArrow(false));
    }

    /// The arrow held down on the vertical or the horizontal scroller.
    fn heldArrow(w: *const FolderWindow, vertical: bool) ui.ScrollerArrow {
        const a = w.held_arrow orelse return .none;
        return if (a.vertical == vertical) a.arrow else .none;
    }

    /// The rename field, over the name, in window coordinates. As in
    /// Tracker, it fits the text and grows with it, centred under an
    /// icon, up to 30 ems wide, or to the Name column's edge in the
    /// list; past that the text scrolls. `widest` gives the width it may
    /// grow to.
    fn renameRect(w: *const FolderWindow, g: Geometry, widest: bool) Rect {
        const f = w.app.style.normal();
        const r = w.rename orelse return .{};
        const e = w.folder.find(r.name) orelse return .{};
        const idx = (@intFromPtr(e) - @intFromPtr(w.folder.entries.items.ptr)) / @sizeOf(Entry);
        const slot = w.slotOf(idx) orelse return .{};
        const lr = w.itemRects(w.slots.items[slot], false).label;
        const x0 = lr.x - 2;
        const max_w = if (w.state.view == .list) w.columns(g.viewport.w)[0].width - 2 - x0 else @min(30 * ui.textWidth(f, "M"), g.viewport.w);
        // The field's inset on each side, and a pixel for the cursor;
        // an empty name keeps an em's room.
        const pad = 2 * (r.field.offsetWidth() + 1) + 1;
        const text_w = @max(ui.textWidth(f, "M"), ui.textWidth(f, r.field.text.items));
        const fw = if (widest) max_w else @min(max_w, text_w + pad);
        const vp = g.viewport;
        const cx = lr.x + @divTrunc(lr.w, 2) + vp.x - w.scroll_x;
        // Centred under an icon, inside the window.
        const x = if (w.state.view == .icons) @max(vp.x, @min(cx - @divTrunc(fw, 2), vp.x + vp.w - fw)) else x0 + vp.x - w.scroll_x;
        return .{ .x = x, .y = lr.y - 2 + g.viewport.y - w.scroll_y, .w = fw, .h = @as(i32, @intCast(f.height)) + 6 };
    }

    /// Sizes the rename field to its text, or to the `widest` it may
    /// grow to while an edit is made, so the text scrolls only once the
    /// field cannot grow.
    fn sizeRename(w: *FolderWindow, widest: bool) void {
        const r = &(w.rename orelse return);
        r.field.rect = w.renameRect(w.geometry(), widest);
    }

    // ---- scrollers ----

    /// The scroller's values for one axis: where, how much shows, how much
    /// there is, all counted from the content's top or left.
    fn axis(w: *const FolderWindow, vertical: bool) [3]i32 {
        const g = w.geometry();
        const min = w.minScroll(vertical);
        return if (vertical)
            .{ w.scroll_y - min, g.viewport.h, w.extent_h - min }
        else
            .{ w.scroll_x - min, g.viewport.w, w.extent_w - min };
    }

    fn scrollBy(w: *FolderWindow, vertical: bool, d: i32) void {
        if (vertical) w.scroll_y += d else w.scroll_x += d;
        w.clampScroll();
        w.surface.redraw();
    }

    /// A press on a scroller: an arrow steps, the trough pages, the knob
    /// is dragged.
    fn pressScroller(w: *FolderWindow, r: Rect, vertical: bool, x: i32, y: i32) void {
        const v = w.axis(vertical);
        const p = ui.scrollerParts(r, if (vertical) .vertical else .horizontal, v[0], v[1], v[2]);
        const step = w.metrics().cell_h;
        if (p.less.contains(.{ .x = x, .y = y })) {
            w.held_arrow = .{ .vertical = vertical, .arrow = .less };
            return w.scrollBy(vertical, -step);
        }
        if (p.more.contains(.{ .x = x, .y = y })) {
            w.held_arrow = .{ .vertical = vertical, .arrow = .more };
            return w.scrollBy(vertical, step);
        }
        const k = p.knob orelse return;
        if (k.contains(.{ .x = x, .y = y })) {
            w.scroll_drag = .{ .vertical = vertical, .grab = if (vertical) y - k.y else x - k.x };
            return;
        }
        const before = if (vertical) y < k.y else x < k.x;
        w.scrollBy(vertical, if (before) -(v[1] - step) else v[1] - step);
    }

    fn dragScroller(w: *FolderWindow, sd: ScrollDrag, x: i32, y: i32) void {
        const g = w.geometry();
        const r = (if (sd.vertical) g.vbar else g.hbar) orelse return;
        const v = w.axis(sd.vertical);
        const p = ui.scrollerParts(r, if (sd.vertical) .vertical else .horizontal, v[0], v[1], v[2]);
        const k = p.knob orelse return;
        const len = if (sd.vertical) p.trough.h else p.trough.w;
        const kl = if (sd.vertical) k.h else k.w;
        const span = len - kl;
        if (span <= 0) return;
        const t0 = if (sd.vertical) p.trough.y else p.trough.x;
        const off = std.math.clamp((if (sd.vertical) y else x) - sd.grab - t0, 0, span);
        const pos = @divTrunc(off * (v[2] - v[1]) + @divTrunc(span, 2), span);
        const min = w.minScroll(sd.vertical);
        if (sd.vertical) w.scroll_y = min + pos else w.scroll_x = min + pos;
        w.clampScroll();
        w.surface.redraw();
    }

    /// Sizes a list column to show its title and each shown entry's text
    /// whole.
    fn fitColumn(w: *FolderWindow, i: usize) void {
        const fnt = w.app.style.normal();
        const key: folder_mod.SortKey = @fromBackingInt(@intCast(i));
        // The title, and the sort order's arrow beside it.
        var width = ui.textWidth(fnt, column_titles[i]) + @as(i32, if (w.sort.key == key) 26 else 12);
        // A name follows its icon.
        const pad = if (key == .name) w.metrics().icon + 16 else 12;
        for (w.slots.items) |s| {
            var buf: [256]u8 = undefined;
            width = @max(width, ui.textWidth(fnt, w.columnText(&w.folder.entries.items[s.entry], key, &buf)) + pad);
        }
        w.state.columns[i] = @max(min_column, width);
        w.layout_dirty = true;
        w.surface.redraw();
    }

    fn dragColumn(w: *FolderWindow, cd: ColumnDrag, x: i32) void {
        const h = w.geometry().header orelse return;
        w.state.columns[cd.index] = @max(min_column, x - h.x + w.scroll_x - cd.left);
        w.layout_dirty = true;
        w.surface.redraw();
    }

    // ---- selection ----

    /// The selected entries' paths, owned by the caller (free with
    /// `freePaths`).
    pub fn selectedPaths(w: *const FolderWindow) std.ArrayList([]const u8) {
        var out: std.ArrayList([]const u8) = .empty;
        for (w.slots.items) |s| {
            const e = &w.folder.entries.items[s.entry];
            if (!e.selected) continue;
            var pb: [std.fs.max_path_bytes]u8 = undefined;
            const p = gpa.dupe(u8, e.path(w.folder, &pb)) catch continue;
            out.append(gpa, p) catch gpa.free(p);
        }
        return out;
    }

    pub fn freePaths(list: *std.ArrayList([]const u8)) void {
        for (list.items) |p| gpa.free(p);
        list.deinit(gpa);
    }

    /// The selected entry, when exactly one is.
    fn soleSelected(w: *FolderWindow) ?*Entry {
        var found: ?*Entry = null;
        for (w.slots.items) |s| {
            const e = &w.folder.entries.items[s.entry];
            if (!e.selected) continue;
            if (found != null) return null;
            found = e;
        }
        return found;
    }

    fn anySelected(w: *const FolderWindow) bool {
        for (w.slots.items) |s| if (w.folder.entries.items[s.entry].selected) return true;
        return false;
    }

    fn selectSlot(w: *FolderWindow, slot: usize, extend: bool) void {
        if (!extend) w.folder.selectNone();
        w.folder.entries.items[w.slots.items[slot].entry].selected = true;
        w.reveal(slot);
        w.surface.redraw();
    }

    fn updateBand(w: *FolderWindow) void {
        const b = w.band orelse return;
        const x0 = @min(b.x0, b.x1);
        const y0 = @min(b.y0, b.y1);
        const x1 = @max(b.x0, b.x1);
        const y1 = @max(b.y0, b.y1);
        for (w.slots.items) |s| w.folder.entries.items[s.entry].selected = b.base[s.entry];
        // Only the items whose cells the band meets can be in it.
        for (w.slotsIn(.{ .x = x0, .y = y0, .w = x1 - x0 + 1, .h = y1 - y0 + 1 })) |i| {
            const s = w.slots.items[i];
            const r = w.cachedRects(i);
            const hit = if (w.state.view == .list)
                r.row.y + r.row.h > y0 and r.row.y < y1 and x0 < r.label.x + r.label.w
            else
                intersects(w.imageRect(&w.folder.entries.items[s.entry], r.icon), x0, y0, x1, y1) or intersects(r.label, x0, y0, x1, y1);
            if (hit) w.folder.entries.items[s.entry].selected = true;
        }
        w.surface.redraw();
    }

    /// The slot next to the selected one in a direction: the list's next
    /// row, or the nearest icon that way.
    fn neighbour(w: *FolderWindow, dx: i32, dy: i32) ?usize {
        if (w.slots.items.len == 0) return null;
        var cur: ?usize = null;
        for (w.slots.items, 0..) |s, i| if (w.folder.entries.items[s.entry].selected) {
            cur = i;
        };
        const from = cur orelse return 0;
        if (w.state.view == .list) {
            if (dy > 0) return @min(from + 1, w.slots.items.len - 1);
            if (dy < 0) return from -| 1;
            return from;
        }
        const a = w.slots.items[from];
        var best: ?usize = null;
        var best_d: i64 = std.math.maxInt(i64);
        for (w.slots.items, 0..) |s, i| {
            if (i == from) continue;
            const ex = s.x - a.x;
            const ey = s.y - a.y;
            // Ahead in the direction, and more along it than across it.
            const along = ex * dx + ey * dy;
            const across = if (dx != 0) @abs(ey) else @abs(ex);
            if (along <= 0 or across * 2 > @abs(along) * 3) continue;
            const d = @as(i64, along) * along + @as(i64, across) * across * 4;
            if (d < best_d) {
                best_d = d;
                best = i;
            }
        }
        return best orelse from;
    }

    /// Type-ahead: selects the first item whose name starts with what was
    /// typed in the last second.
    fn typeAhead(w: *FolderWindow, text: []const u8) void {
        const now = ops.monotonicMs();
        if (now - w.typeahead_ms > typeahead_ms) w.typeahead_len = 0;
        w.typeahead_ms = now;
        const n = @min(text.len, w.typeahead.len - w.typeahead_len);
        @memcpy(w.typeahead[w.typeahead_len..][0..n], text[0..n]);
        w.typeahead_len += n;
        const prefix = w.typeahead[0..w.typeahead_len];
        // Slots are in sort order, so the first match is the one listed first.
        for (w.slots.items, 0..) |s, i| {
            const name = w.folder.entries.items[s.entry].name;
            if (name.len >= prefix.len and std.ascii.eqlIgnoreCase(name[0..prefix.len], prefix)) return w.selectSlot(i, false);
        }
    }

    // ---- renaming ----

    pub fn startRename(w: *FolderWindow, name: []const u8) void {
        if (w.folder.disks or w.isTrash()) return;
        w.cancelRename();
        const z = gpa.dupeSentinel(u8, name, 0) catch return;
        var field = ui.TextField.init(w.app.style.normal(), .{ .h = @as(i32, @intCast(w.app.style.normal().height)) + 6 });
        field.setText(gpa, name) catch {};
        w.rename = .{ .name = z, .field = field };
        // The name without its extension, as Tracker selects it.
        var stem = name.len;
        if (std.mem.lastIndexOfScalar(u8, name, '.')) |dot| if (dot > 0) {
            stem = dot;
        };
        const f = &w.rename.?.field;
        f.select(0, stem);
        // Scrolled to the start, as Tracker shows a long name.
        f.view_position = 0;
        w.sizeRename(false);
        if (w.folder.find(name)) |e| {
            const idx = (@intFromPtr(e) - @intFromPtr(w.folder.entries.items.ptr)) / @sizeOf(Entry);
            if (w.slotOf(idx)) |s| w.reveal(s);
        }
        w.surface.redraw();
    }

    pub fn cancelRename(w: *FolderWindow) void {
        if (w.rename) |*r| {
            gpa.free(r.name);
            r.field.deinit(gpa);
        }
        w.rename = null;
        w.rename_drag = false;
        w.surface.redraw();
    }

    /// Renames the file to what the field holds, keeping its place.
    fn commitRename(w: *FolderWindow) void {
        const r = &(w.rename orelse return);
        const new = std.mem.trim(u8, r.field.text.items, " ");
        if (new.len == 0 or std.mem.eql(u8, new, r.name)) return w.cancelRename();
        if (std.mem.indexOfScalar(u8, new, '/') != null or std.mem.eql(u8, new, ".") or std.mem.eql(u8, new, "..")) {
            w.app.alert("Cannot Rename", "A name cannot contain \u{201c}/\u{201d}, or be \u{201c}.\u{201d} or \u{201c}..\u{201d}.");
            return;
        }
        var ob: [std.fs.max_path_bytes]u8 = undefined;
        var nb: [std.fs.max_path_bytes]u8 = undefined;
        const old_path = w.folder.pathOf(r.name, &ob);
        const new_path = w.folder.pathOf(new, &nb);
        // A change of case alone is the same name on some file systems.
        if (ops.exists(new_path) and !std.ascii.eqlIgnoreCase(new, r.name)) {
            var mb: [600]u8 = undefined;
            w.app.alert("Cannot Rename", std.fmt.bufPrint(&mb, "There is already an item called \u{201c}{s}\u{201d} in this folder.", .{new}) catch "The name is taken.");
            return;
        }
        if (c.rename(old_path.ptr, new_path.ptr) != 0) {
            var mb: [600]u8 = undefined;
            w.app.alert("Cannot Rename", std.fmt.bufPrint(&mb, "\u{201c}{s}\u{201d} cannot be renamed: {s}.", .{ r.name, std.mem.span(c.strerror(std.c._errno().*)) }) catch "The item cannot be renamed.");
            return w.cancelRename();
        }
        // A folder's window and saved state go with it.
        if (ops.isDirectory(new_path)) w.app.folderMoved(old_path, new_path);
        // The item keeps its place under its new name.
        for ([_]View{ .icons, .mini }) |v| if (w.state.places(v).get(r.name)) |p| w.state.setPlace(v, new, p);
        var pos: ?[2]i32 = null;
        if (w.folder.find(r.name)) |e| pos = e.pos;
        const new_name = gpa.dupe(u8, new) catch return w.cancelRename();
        defer gpa.free(new_name);
        w.cancelRename();
        w.reloadNow();
        w.folder.selectNone();
        if (w.folder.find(new_name)) |e| {
            e.selected = true;
            if (e.pos == null) e.pos = pos;
        }
        w.layout_dirty = true;
        w.surface.redraw();
    }

    fn renameKey(w: *FolderWindow, k: anytype) void {
        const r = &w.rename.?;
        switch (k.sym) {
            c.XKB_KEY_Return, c.XKB_KEY_KP_Enter, c.XKB_KEY_Tab => return w.commitRename(),
            c.XKB_KEY_Escape => return w.cancelRename(),
            else => {},
        }
        w.sizeRename(true);
        defer w.sizeRename(false);
        const result = r.field.key(gpa, .fromKeysym(k.sym, k.utf8), .{ .shift = k.mods.shift, .ctrl = k.mods.ctrl }) catch return;
        switch (result) {
            .copy, .cut => |what| {
                const text = r.field.selectedText();
                if (text.len > 0) {
                    const items = [_]display.PayloadItem{ .{ .mime = "text/plain;charset=utf-8", .data = text }, .{ .mime = "text/plain", .data = text } };
                    w.app.disp.setSelection(.{ .items = &items });
                    if (what == .cut) r.field.replaceSelection(gpa, "") catch {};
                }
            },
            .paste => w.app.disp.readSelection("text/plain;charset=utf-8", w, onPasteText),
            else => {},
        }
        w.surface.redraw();
    }

    fn onPasteText(ctx: ?*anyopaque, data: []const u8) void {
        const w: *FolderWindow = @ptrCast(@alignCast(ctx));
        if (!w.app.windowAlive(w)) return;
        const r = &(w.rename orelse return);
        // A name is one line.
        const line = std.mem.sliceTo(data, '\n');
        w.sizeRename(true);
        r.field.paste(gpa, std.mem.trim(u8, line, "\r")) catch {};
        w.sizeRename(false);
        w.surface.redraw();
    }

    // ---- input ----

    fn input(ctx: *anyopaque, ev: display.Input) void {
        const w: *FolderWindow = @ptrCast(@alignCast(ctx));
        switch (ev) {
            .motion => |p| w.motion(p.x, p.y),
            .leave => {},
            .press => |p| w.pressed(p.x, p.y, p.button, p.time),
            .release => |p| w.released(p.x, p.y, p.button),
            .scroll => |s| {
                const step = w.metrics().cell_h;
                const horizontal = s.horizontal or w.app.disp.mods.shift;
                w.scrollBy(!horizontal, s.steps * if (w.state.view == .list) step * 3 else @divTrunc(step, 2));
            },
            .key => |k| w.keyPressed(k),
            .focus => w.surface.redraw(),
        }
    }

    fn motion(w: *FolderWindow, x: i32, y: i32) void {
        w.mx = x;
        w.my = y;
        if (w.scroll_drag) |sd| return w.dragScroller(sd, x, y);
        if (w.column_drag) |cd| return w.dragColumn(cd, x);
        if (w.rename_drag) {
            if (w.rename) |*r| r.field.drag(x - r.field.rect.x);
            w.surface.redraw();
            return;
        }
        const g = w.geometry();
        const cp = w.toContent(g, x, y);
        if (w.band) |*b| {
            b.x1 = cp[0];
            b.y1 = cp[1];
            // Scroll when the band reaches the edge.
            if (y < g.viewport.y) w.scroll_y -= 8 else if (y > g.viewport.y + g.viewport.h) w.scroll_y += 8;
            w.clampScroll();
            return w.updateBand();
        }
        const p = &(w.press orelse {
            // Over a column title's edge, the pointer shows it can be
            // dragged; over the name being edited, an I-beam.
            const on_edge = if (g.header) |h| w.columnEdge(h, x, y) != null else false;
            const on_field = if (w.rename) |*r| r.field.rect.contains(.{ .x = x, .y = y }) else false;
            w.surface.setCursor(if (on_edge) .col_resize else if (on_field) .text else .default);
            return;
        });
        if (p.dragged) return;
        if (@abs(x - p.x) < drag_threshold and @abs(y - p.y) < drag_threshold) return;
        p.dragged = true;
        w.rename_at = null;
        w.menu_at = null;
        const pc = w.toContent(g, p.x, p.y);
        if (p.slot) |slot| {
            // Drag the selected items.
            var paths = w.selectedPaths();
            defer freePaths(&paths);
            const e = &w.folder.entries.items[w.slots.items[slot].entry];
            const px: u32 = @intFromFloat(@ceil(48 * w.surface.scale()));
            const icon = w.app.iconFor(w.folder, e, px);
            w.app.beginDrag(w, paths.items, icon, pc, p.secondary);
        } else {
            const base = gpa.alloc(bool, w.folder.entries.items.len) catch return;
            for (w.folder.entries.items, 0..) |e, i| base[i] = (p.mods.ctrl or p.mods.shift) and e.selected;
            w.band = .{ .x0 = pc[0], .y0 = pc[1], .x1 = cp[0], .y1 = cp[1], .base = base };
            w.updateBand();
        }
    }

    fn pressed(w: *FolderWindow, x: i32, y: i32, button: u32, time: u32) void {
        w.mx = x;
        w.my = y;
        const app = w.app;
        const mods = app.disp.mods;
        const g = w.geometry();
        if (w.rename) |*r| {
            if (r.field.rect.contains(.{ .x = x, .y = y }) and button == c.BTN_LEFT) {
                r.field.press(x - r.field.rect.x);
                w.rename_drag = true;
                w.surface.redraw();
                return;
            }
            w.commitRename();
        }
        w.rename_at = null;
        if (button == c.BTN_LEFT) {
            if (g.vbar) |r| if (r.contains(.{ .x = x, .y = y })) return w.pressScroller(r, true, x, y);
            if (g.hbar) |r| if (r.contains(.{ .x = x, .y = y })) return w.pressScroller(r, false, x, y);
            if (g.path_button.contains(.{ .x = x, .y = y })) return w.openPathMenu(g);
            if (g.header) |h| if (h.contains(.{ .x = x, .y = y })) return w.pressHeader(h, x, y, time);
        }
        if (!g.viewport.contains(.{ .x = x, .y = y })) return;
        const cp = w.toContent(g, x, y);
        const hit = w.hitAt(cp[0], cp[1]);
        if (button == c.BTN_RIGHT) {
            if (hit) |h| {
                // As in Tracker, the item's menu waits to see whether the
                // press becomes a drag.
                const e = &w.folder.entries.items[w.slots.items[h.slot].entry];
                if (!e.selected) w.selectSlot(h.slot, false);
                w.press = .{ .x = x, .y = y, .slot = h.slot, .mods = mods, .secondary = true };
                w.menu_at = ops.monotonicMs() + menu_hold_ms;
                w.armTimer();
            } else w.windowMenu(x, y);
            return;
        }
        if (button == c.BTN_MIDDLE) {
            // Tracker opens a folder with the middle button and closes this one.
            if (hit) |h| {
                w.selectSlot(h.slot, false);
                w.run(cmd(.open_and_close), null);
            }
            return;
        }
        if (button != c.BTN_LEFT) return;
        const extend = mods.shift or mods.ctrl;
        if (hit) |h| {
            const entry = w.slots.items[h.slot].entry;
            const e = &w.folder.entries.items[entry];
            const double = w.last_click_entry == entry and time -% w.last_click_time < double_click_ms;
            w.last_click_entry = entry;
            w.last_click_time = time;
            if (double and !extend) {
                w.last_click_entry = null;
                w.folder.selectNone();
                e.selected = true;
                w.surface.redraw();
                w.run(cmd(if (mods.alt) .open_and_close else .open), null);
                return;
            }
            const was_sole = e.selected and w.folder.selectedCount() == 1;
            if (extend) {
                e.selected = !e.selected;
            } else if (!e.selected) {
                w.folder.selectNone();
                e.selected = true;
            }
            w.press = .{ .x = x, .y = y, .slot = h.slot, .was_sole = was_sole, .on_label = h.on_label, .mods = mods };
        } else {
            w.last_click_entry = null;
            if (!extend) w.folder.selectNone();
            w.press = .{ .x = x, .y = y, .slot = null, .mods = mods };
        }
        w.surface.redraw();
    }

    fn released(w: *FolderWindow, x: i32, y: i32, button: u32) void {
        if (button == c.BTN_RIGHT) {
            const p = w.press orelse return;
            if (!p.secondary) return;
            w.press = null;
            w.menu_at = null;
            if (!p.dragged) w.itemMenu(x, y);
            return;
        }
        if (button != c.BTN_LEFT) return;
        w.scroll_drag = null;
        w.column_drag = null;
        w.rename_drag = false;
        if (w.held_arrow != null) {
            w.held_arrow = null;
            w.surface.redraw();
        }
        if (w.band) |b| {
            gpa.free(b.base);
            w.band = null;
            w.surface.redraw();
        }
        const p = w.press orelse return;
        w.press = null;
        if (p.dragged) return;
        const slot = p.slot orelse return;
        if (slot >= w.slots.items.len) return;
        const e = &w.folder.entries.items[w.slots.items[slot].entry];
        if (p.mods.shift or p.mods.ctrl) return;
        if (p.was_sole and p.on_label) {
            // A click on the name of the selected item renames it, unless a
            // second click makes it a double click.
            if (w.rename_pending) |n| gpa.free(n);
            w.rename_pending = gpa.dupeSentinel(u8, e.name, 0) catch null;
            w.rename_at = ops.monotonicMs() + rename_delay_ms;
            w.armTimer();
            return;
        }
        // A click on one of several selected items selects it alone.
        w.folder.selectNone();
        e.selected = true;
        w.surface.redraw();
    }

    /// A press on a list column title's edge resizes the column, and a
    /// double click fits it to what it shows; a click on the title sorts
    /// by it, or reverses the order.
    fn pressHeader(w: *FolderWindow, h: Rect, x: i32, y: i32, time: u32) void {
        if (w.columnEdge(h, x, y)) |cd| {
            if (w.last_edge_click) |l| if (l.index == cd.index and time -% l.time < double_click_ms) {
                w.last_edge_click = null;
                return w.fitColumn(cd.index);
            };
            w.last_edge_click = .{ .index = cd.index, .time = time };
            w.column_drag = cd;
            return;
        }
        var cx = h.x - w.scroll_x;
        for (w.columns(w.geometry().viewport.w)) |col| {
            if (x >= cx and x < cx + col.width) {
                if (w.sort.key == col.key) w.sort.descending = !w.sort.descending else {
                    w.sort.key = col.key;
                    w.sort.descending = false;
                }
                w.layout_dirty = true;
                w.surface.redraw();
                return;
            }
            cx += col.width;
        }
    }

    fn keyPressed(w: *FolderWindow, k: anytype) void {
        const app = w.app;
        if (app.menus.isOpen() and app.menus.key(k.sym)) return;
        if (w.rename != null) return w.renameKey(k);
        const m = k.mods;
        if (m.ctrl) {
            const C = Cmd;
            const action: ?C = switch (k.sym) {
                c.XKB_KEY_o, c.XKB_KEY_Down => if (m.alt) C.open_and_close else C.open,
                c.XKB_KEY_Up => .open_parent,
                c.XKB_KEY_i => .get_info,
                c.XKB_KEY_e => .rename,
                c.XKB_KEY_d => .duplicate,
                c.XKB_KEY_l => .make_link,
                c.XKB_KEY_x => .cut,
                c.XKB_KEY_c => .copy,
                c.XKB_KEY_v => .paste,
                c.XKB_KEY_t => if (w.isTrash()) C.delete else C.trash,
                c.XKB_KEY_a => .select_all,
                c.XKB_KEY_A => .select_matching,
                c.XKB_KEY_I => .invert_selection,
                c.XKB_KEY_y => .resize_to_fit,
                c.XKB_KEY_1 => .view_icons,
                c.XKB_KEY_2 => .view_mini,
                c.XKB_KEY_3 => .view_list,
                c.XKB_KEY_h => .toggle_hidden,
                c.XKB_KEY_k => .clean_up,
                c.XKB_KEY_n, c.XKB_KEY_N => .new_folder,
                c.XKB_KEY_w => .close,
                c.XKB_KEY_q => .quit,
                c.XKB_KEY_r => .terminal,
                else => null,
            };
            if (action) |a| w.run(cmd(a), null);
            return;
        }
        switch (k.sym) {
            c.XKB_KEY_Return, c.XKB_KEY_KP_Enter => w.run(cmd(if (m.alt) .open_and_close else .open), null),
            c.XKB_KEY_F2 => w.run(cmd(.rename), null),
            c.XKB_KEY_Delete => w.run(cmd(if (m.shift or w.isTrash()) .delete else .trash), null),
            c.XKB_KEY_BackSpace => w.run(cmd(.open_parent), null),
            c.XKB_KEY_Escape => {
                w.folder.selectNone();
                w.surface.redraw();
            },
            c.XKB_KEY_Menu, c.XKB_KEY_F10 => {
                const g = w.geometry();
                if (w.anySelected()) w.itemMenu(g.viewport.x + 20, g.viewport.y + 20) else w.windowMenu(g.viewport.x + 20, g.viewport.y + 20);
            },
            c.XKB_KEY_Left, c.XKB_KEY_Right, c.XKB_KEY_Up, c.XKB_KEY_Down => {
                const d: [2]i32 = switch (k.sym) {
                    c.XKB_KEY_Left => .{ -1, 0 },
                    c.XKB_KEY_Right => .{ 1, 0 },
                    c.XKB_KEY_Up => .{ 0, -1 },
                    else => .{ 0, 1 },
                };
                if (w.neighbour(d[0], d[1])) |s| w.selectSlot(s, m.shift);
            },
            c.XKB_KEY_Home => if (w.slots.items.len > 0) w.selectSlot(0, false),
            c.XKB_KEY_End => if (w.slots.items.len > 0) w.selectSlot(w.slots.items.len - 1, false),
            c.XKB_KEY_Page_Up => w.scrollBy(true, -w.geometry().viewport.h),
            c.XKB_KEY_Page_Down => w.scrollBy(true, w.geometry().viewport.h),
            else => if (k.utf8.len > 0 and k.utf8[0] >= 0x20 and k.utf8[0] != 0x7f and !m.alt) w.typeAhead(k.utf8),
        }
    }

    // ---- drag and drop ----

    /// Where a drop at window point (x, y) would go: a folder's icon (by
    /// entry index), or the window itself.
    fn dropAt(w: *FolderWindow, x: i32, y: i32) struct { entry: ?usize, here: bool } {
        const g = w.geometry();
        if (!g.well.contains(.{ .x = x, .y = y })) return .{ .entry = null, .here = false };
        const own = if (w.app.drag) |d| d.origin == w else false;
        const cp = w.toContent(g, x, y);
        if (w.hitAt(cp[0], cp[1])) |h| {
            const i = w.slots.items[h.slot].entry;
            const e = &w.folder.entries.items[i];
            const takes = e.isDir() or (w.folder.disks and e.target != null);
            if (takes and !(own and e.selected)) return .{ .entry = i, .here = false };
        }
        return .{ .entry = null, .here = !w.folder.disks and !w.isTrash() or (w.isTrash() and !own) };
    }

    /// Times how long a drag rests on a folder (`entry`), to spring it
    /// open; null when it is on none.
    fn aimSpring(w: *FolderWindow, entry: ?usize) void {
        if (entry == w.spring_entry) return;
        w.spring_entry = entry;
        w.spring_at = if (entry != null) ops.monotonicMs() + spring_delay_ms else null;
        w.armTimer();
    }

    fn onDnd(ctx: *anyopaque, ev: display.Dnd) display.DndReply {
        const w: *FolderWindow = @ptrCast(@alignCast(ctx));
        const own = if (w.app.drag) |d| d.origin == w else false;
        switch (ev) {
            .enter, .motion => {
                const p: [2]i32 = switch (ev) {
                    .enter => |e| .{ e.x, e.y },
                    .motion => |e| .{ e.x, e.y },
                    else => unreachable,
                };
                if (ev == .enter) w.app.dragEntered(w);
                const t = w.dropAt(p[0], p[1]);
                w.drop_target = t.entry;
                w.drop_here = t.here;
                w.aimSpring(t.entry);
                w.ghost = if (own and t.entry == null and w.state.view != .list and w.geometry().well.contains(.{ .x = p[0], .y = p[1] })) p else null;
                w.surface.redraw();
                if (t.entry != null) return .move;
                if (own) return if (w.ghost != null) .move else .none;
                // A sprung window takes a drop as its folder's icon would.
                if (t.here and w.app.isSprung(w)) return .move;
                return if (t.here) .copy else .none;
            },
            .leave => {
                w.aimSpring(null);
                w.drop_target = null;
                w.drop_here = false;
                w.ghost = null;
                w.surface.redraw();
                return .none;
            },
            .drop => |d| {
                w.aimSpring(null);
                defer {
                    w.drop_target = null;
                    w.drop_here = false;
                    w.ghost = null;
                    w.surface.redraw();
                    // Another program's drag ends here; the file manager's
                    // own close them when they end, wherever that is.
                    if (w.app.drag == null) w.app.closeSprung();
                }
                const t = w.dropAt(d.x, d.y);
                if (own and t.entry == null) {
                    // Icons moved within the window.
                    if (w.state.view != .list) w.moveSelected(d.x, d.y);
                    return d.action;
                }
                var dest_buf: [std.fs.max_path_bytes]u8 = undefined;
                const dest: []const u8 = if (t.entry) |i| w.folder.entries.items[i].path(w.folder, &dest_buf) else if (t.here) w.folder.path else return .none;
                var parsed: std.ArrayList([:0]u8) = .empty;
                defer {
                    for (parsed.items) |p| gpa.free(p);
                    parsed.deinit(gpa);
                }
                var list: std.ArrayList([]const u8) = .empty;
                defer list.deinit(gpa);
                if (w.app.drag) |drag| {
                    for (drag.paths.items) |p| list.append(gpa, p) catch {};
                    if (drag.secondary and !std.mem.eql(u8, dest, w.app.trash_files)) {
                        w.app.askDrop(w, list.items, dest, d.x, d.y);
                        return d.action;
                    }
                } else if (d.uris) |u| {
                    parsed = ops.parseUriList(u);
                    for (parsed.items) |p| list.append(gpa, p) catch {};
                }
                w.app.dropFiles(list.items, dest, d.action, false);
                return d.action;
            },
        }
    }

    /// Moves the selected icons by how far the pointer went since the press.
    fn moveSelected(w: *FolderWindow, x: i32, y: i32) void {
        const d = w.app.drag orelse return;
        const cp = w.toContent(w.geometry(), x, y);
        var moved = w.dragged(cp[0] - d.press[0], cp[1] - d.press[1]);
        defer moved.deinit(gpa);
        w.settle(moved.items);
    }

    // ---- commands ----

    fn target(w: *FolderWindow) menu.Target {
        return .{ .ctx = w, .choose = runCmd };
    }

    fn runCmd(ctx: *anyopaque, id: usize, arg: ?[]const u8) void {
        const w: *FolderWindow = @ptrCast(@alignCast(ctx));
        if (!w.app.windowAlive(w)) return;
        w.run(@intCast(id), arg);
    }

    pub fn run(w: *FolderWindow, c_: u32, arg: ?[]const u8) void {
        const app = w.app;
        const f = w.folder;
        var sel = w.selectedPaths();
        defer freePaths(&sel);
        const which: Cmd = @fromBackingInt(@intCast(c_));
        switch (which) {
            // The drop menu's entries go to `App.askDrop`'s target.
            .none, .drop_move, .drop_copy, .drop_link => {},
            .open, .open_and_close => {
                for (w.slots.items) |s| {
                    const e = &f.entries.items[s.entry];
                    if (!e.selected) continue;
                    // A volume not mounted is mounted first, or unlocked.
                    if (e.object) |o| if (e.target == null) {
                        app.udisks.open(o, e.name);
                        continue;
                    };
                    var pb: [std.fs.max_path_bytes]u8 = undefined;
                    const p = e.path(f, &pb);
                    if (e.isDir() or e.target != null) _ = app.openFolder(p) else app.openFile(p, e.mime);
                }
                if (which == .open_and_close and sel.items.len > 0) w.closeLater();
            },
            .open_path => if (arg) |p| app.openPath(p),
            .open_with => if (arg) |id| if (app.apps.find(id)) |a| {
                app.apps.launch(a, sel.items, f.path);
            },
            .set_default => if (arg) |id| if (w.soleSelected()) |e| {
                app.apps.setDefault(e.mime orelse return, id);
            },
            .get_info => {
                if (sel.items.len == 0) return panels.info(app, f.path);
                for (sel.items) |p| if (!std.mem.startsWith(u8, p, Folder.disks_path)) panels.info(app, p);
            },
            .folder_info => if (!f.disks) panels.info(app, f.path),
            .rename => if (w.soleSelected()) |e| w.startRename(e.name),
            .duplicate => app.startJob(.duplicate, sel.items, null),
            .make_link => app.startJob(.link, sel.items, f.path),
            .cut, .copy => app.setClipboard(sel.items, which == .cut),
            .paste => if (!f.disks) app.paste(f.path),
            .paste_into => if (arg) |p| app.paste(p),
            .trash => {
                if (w.isTrash()) return w.run(cmd(.delete), null);
                if (f.disks) return;
                app.startJob(.trash, sel.items, null);
            },
            .delete => {
                if (sel.items.len == 0 or f.disks) return;
                var mb: [700]u8 = undefined;
                const msg = if (sel.items.len == 1)
                    std.fmt.bufPrint(&mb, "Delete \u{201c}{s}\u{201d} for ever? It cannot be brought back.", .{std.fs.path.basename(sel.items[0])}) catch ""
                else
                    std.fmt.bufPrint(&mb, "Delete these {d} items for ever? They cannot be brought back.", .{sel.items.len}) catch "";
                panels.confirm(app, "Delete", msg, "Delete", .{ .kind = .delete, .paths = sel.items });
            },
            .restore => if (w.isTrash()) app.startJob(.restore, sel.items, null),
            .empty_trash => app.emptyTrash(),
            .mount => if (w.soleSelected()) |e| if (e.object) |o| app.udisks.mount(o, e.name, false),
            .unmount => if (w.soleSelected()) |e| if (e.object) |o| app.udisks.unmount(o, e.name),
            .eject, .power_off => if (w.soleSelected()) |e| if (e.object) |o| app.udisks.eject(o, e.name, which == .power_off),
            .new_folder => w.newFolder(),
            .new_from_template => if (arg) |p| {
                const one = [_][]const u8{p};
                app.startJob(.copy, &one, f.path);
            },
            .view_icons, .view_mini, .view_list => w.setView(switch (which) {
                .view_icons => .icons,
                .view_mini => .mini,
                else => .list,
            }),
            .toggle_hidden => {
                f.show_hidden = !f.show_hidden;
                if (!f.show_hidden) for (f.entries.items) |*e| if (e.hidden) {
                    e.selected = false;
                };
                w.layout_dirty = true;
            },
            .sort_name, .sort_size, .sort_modified, .sort_kind => {
                w.sort.key = switch (which) {
                    .sort_name => .name,
                    .sort_size => .size,
                    .sort_modified => .modified,
                    else => .kind,
                };
                w.layout_dirty = true;
            },
            .sort_reverse => {
                w.sort.descending = !w.sort.descending;
                w.layout_dirty = true;
            },
            .clean_up => {
                // Back into the grid, in the sort order.
                w.state.clearPlaces(w.state.view);
                for (f.entries.items) |*e| e.pos = null;
                w.scroll_x = 0;
                w.scroll_y = 0;
                w.layout_dirty = true;
            },
            .keep_aligned => {
                w.state.aligned = !w.state.aligned;
                if (w.state.aligned) w.alignIcons();
            },
            .select_all => {
                for (w.slots.items) |s| f.entries.items[s.entry].selected = true;
            },
            .invert_selection => {
                for (w.slots.items) |s| {
                    const e = &f.entries.items[s.entry];
                    e.selected = !e.selected;
                }
            },
            .select_matching => panels.select(app, f.path),
            .resize_to_fit => w.resizeToFit(),
            .move_to, .copy_to, .link_to => if (arg) |dest| {
                if (sel.items.len == 0 or f.disks or w.isTrash()) return;
                app.dropFiles(sel.items, dest, switch (which) {
                    .move_to => .move,
                    .copy_to => .copy,
                    else => .link,
                }, true);
            },
            .open_parent => {
                if (f.disks) return;
                const parent: []const u8 = if (std.mem.eql(u8, f.path, "/")) Folder.disks_path else std.fs.path.dirname(f.path) orelse return;
                const pw = app.openFolder(parent) orelse return;
                pw.selectOnlyName(std.fs.path.basename(f.path));
                if (app.disp.mods.alt) w.closeLater();
            },
            .open_disks => _ = app.openFolder(Folder.disks_path),
            .terminal => app.terminal(if (f.disks) app.home else f.path),
            .close => w.closeLater(),
            .quit => app.quit(),
        }
        if (app.windowAlive(w)) w.surface.redraw();
    }

    fn setView(w: *FolderWindow, v: View) void {
        if (w.state.view == v) return;
        w.state.view = v;
        for (w.folder.entries.items) |*e| e.pos = null;
        w.applyPlaces();
        w.scroll_x = 0;
        w.scroll_y = 0;
        w.layout_dirty = true;
        w.layoutIfNeeded();
        w.revealSelection();
    }

    /// Tracker's Resize to Fit: the window takes the size of its items, as
    /// far as the screen allows. Icons that were never moved keep their
    /// rows, as a well that just holds them has room for as many columns.
    fn resizeToFit(w: *FolderWindow) void {
        w.layoutIfNeeded();
        const g = w.geometry();
        // The status bar, and in the list the column titles.
        const chrome_h = w.height - g.viewport.h;
        var width: i32 = 0;
        if (w.state.view == .list) {
            // The columns at their own widths, the name's not stretched.
            for (w.columns(0)) |col| width += col.width;
        } else width = w.extent_w - w.minScroll(false);
        var height = w.extent_h - w.minScroll(true) + chrome_h;
        width = @max(width, w.surface.min_w);
        height = @max(height, w.surface.min_h);
        if (w.surface.bounds) |b| {
            const z = w.surface.zoom();
            width = @min(width, @as(i32, @intFromFloat(@as(f32, @floatFromInt(b[0])) / z)));
            height = @min(height, @as(i32, @intFromFloat(@as(f32, @floatFromInt(b[1])) / z)));
        }
        w.surface.resize(width, height);
        w.width = width;
        w.height = height;
        w.layout_dirty = true;
    }

    /// Makes \"New Folder\" and starts renaming it, where the pointer is
    /// when it is over the window.
    fn newFolder(w: *FolderWindow) void {
        const f = w.folder;
        if (f.disks or w.isTrash()) return;
        var pb: [std.fs.max_path_bytes]u8 = undefined;
        var path = ops.join(&pb, f.path, "New Folder");
        if (ops.exists(path)) path = ops.uniqueName(&pb, f.path, "New Folder", "");
        if (c.mkdir(path.ptr, 0o777) != 0) {
            var mb: [400]u8 = undefined;
            w.app.alert("Cannot Make Folder", std.fmt.bufPrint(&mb, "A folder cannot be made here: {s}.", .{std.mem.span(c.strerror(std.c._errno().*))}) catch "A folder cannot be made here.");
            return;
        }
        const name = std.fs.path.basename(path);
        w.reloadNow();
        w.folder.selectNone();
        const g = w.geometry();
        if (w.folder.find(name)) |e| {
            e.selected = true;
            if (w.state.view != .list and g.viewport.contains(.{ .x = w.mx, .y = w.my })) {
                w.layoutIfNeeded();
                const m = w.metrics();
                const cp = w.toContent(g, w.mx, w.my);
                for (w.slots.items) |s| if (&w.folder.entries.items[s.entry] == e) {
                    var moved = [1]Slot{.{ .entry = s.entry, .x = cp[0] - @divTrunc(m.cell_w, 2), .y = cp[1] - @divTrunc(m.icon, 2) - 4 }};
                    w.settle(&moved);
                    break;
                };
            }
        }
        w.layout_dirty = true;
        w.layoutIfNeeded();
        w.startRename(name);
    }

    // ---- menus ----

    /// The menu of the selected items.
    fn itemMenu(w: *FolderWindow, x: i32, y: i32) void {
        const app = w.app;
        const f = w.folder;
        const a = app.menus.alloc();
        app.menus.close();
        var items: std.ArrayList(menu.Item) = .empty;
        const n = f.selectedCount();
        const sole = w.soleSelected();
        const trash = w.isTrash();
        const sep: menu.Item = .{ .separator = true };
        // Tracker's order: the folder's contents on top, then the item
        // itself, the clipboard (second, as in the window menu), and
        // where to file it.
        if (sole) |e| if (e.isDir() and !f.disks) {
            var pb: [std.fs.max_path_bytes]u8 = undefined;
            const p = a.dupe(u8, e.path(f, &pb)) catch "";
            items.append(a, .{ .label = "Contents", .nav = p }) catch {};
            items.append(a, sep) catch {};
        };
        if (f.disks) if (sole) |e| if (std.mem.eql(u8, e.name, "Trash")) {
            items.append(a, .{ .label = "Empty Trash", .id = cmd(.empty_trash), .enabled = !app.trash.isEmpty() }) catch {};
            items.append(a, sep) catch {};
        };
        items.append(a, .{ .label = "Open", .key = "Ctrl+O", .id = cmd(.open) }) catch {};
        // Folders too: editors, terminals and other file managers open
        // inode/directory.
        if (sole) |e| if (e.target == null and !trash and !f.disks) {
            const m = e.mime orelse mime_mod.unknown;
            const list = app.apps.forMime(&app.db, m);
            defer gpa.free(list);
            var with: std.ArrayList(menu.Item) = .empty;
            var defaults: std.ArrayList(menu.Item) = .empty;
            // Open opens a folder here whatever its default is, so a
            // folder's menu has no default to mark or make.
            const dir = e.isDir();
            for (list, 0..) |ap, i| {
                const icon = if (ap.icon) |nm| app.appIcon(nm) else null;
                // Open is what the file manager would do with it.
                if (!std.mem.eql(u8, ap.id, apps_mod.self_id))
                    with.append(a, .{ .label = ap.name, .id = cmd(.open_with), .arg = ap.id, .icon = icon, .key = if (i == 0 and !dir) "Default" else null }) catch {};
                defaults.append(a, .{ .label = ap.name, .id = cmd(.set_default), .arg = ap.id, .icon = icon, .check = i == 0 }) catch {};
            }
            with.append(a, .{ .label = "Other", .sub = app.otherApps(a) }) catch {};
            if (!dir) with.append(a, .{ .label = "Make Default", .sub = defaults.items, .enabled = defaults.items.len > 0 }) catch {};
            items.append(a, .{ .label = "Open With", .sub = with.items }) catch {};
        };
        // A volume not mounted has nothing to tell until it is.
        const unmounted = if (sole) |e| f.disks and e.object != null and e.target == null else false;
        items.append(a, .{ .label = "Get Info", .key = "Ctrl+I", .id = cmd(.get_info), .enabled = !unmounted }) catch {};
        if (f.disks) {
            if (sole) |e| if (e.object) |o| {
                items.append(a, sep) catch {};
                if (e.target != null) {
                    items.append(a, .{ .label = "Unmount", .id = cmd(.unmount) }) catch {};
                } else items.append(a, .{ .label = if (app.udisks.isLocked(o)) "Unlock\u{2026}" else "Mount", .id = cmd(.mount) }) catch {};
                if (app.udisks.canEject(o)) items.append(a, .{ .label = "Eject", .id = cmd(.eject) }) catch {};
                if (app.udisks.canPowerOff(o)) items.append(a, .{ .label = "Power Off", .id = cmd(.power_off) }) catch {};
            };
        } else if (trash) {
            items.append(a, .{ .label = "Delete", .key = "Delete", .id = cmd(.delete) }) catch {};
            items.append(a, .{ .label = "Restore", .id = cmd(.restore) }) catch {};
        } else {
            items.append(a, .{ .label = "Rename", .key = "F2", .id = cmd(.rename), .enabled = n == 1 }) catch {};
            items.append(a, .{ .label = "Duplicate", .key = "Ctrl+D", .id = cmd(.duplicate) }) catch {};
            items.append(a, .{ .label = "Make Link", .key = "Ctrl+L", .id = cmd(.make_link) }) catch {};
            items.append(a, .{ .label = "Move to Trash", .key = "Delete", .id = cmd(.trash) }) catch {};
            items.append(a, sep) catch {};
            items.append(a, .{ .label = "Cut", .key = "Ctrl+X", .id = cmd(.cut) }) catch {};
            items.append(a, .{ .label = "Copy", .key = "Ctrl+C", .id = cmd(.copy) }) catch {};
            if (sole) |e| if (e.isDir()) {
                var pb: [std.fs.max_path_bytes]u8 = undefined;
                items.append(a, .{ .label = "Paste Into", .id = cmd(.paste_into), .arg = a.dupe(u8, e.path(f, &pb)) catch "", .enabled = app.canPaste() }) catch {};
            };
            items.append(a, sep) catch {};
            // Tracker's Move To menus: file the selection anywhere without
            // opening the windows on the way.
            for ([_]struct { []const u8, Cmd }{ .{ "Move To", .move_to }, .{ "Copy To", .copy_to }, .{ "Make Link In", .link_to } }) |m| {
                const places = a.dupe(menu.Item, &.{
                    .{ .label = "Home", .id = cmd(m[1]), .arg = app.home, .nav = App.filingNav(a, m[1], app.home), .icon = app.folderIcon(app.home, 32) },
                    .{ .label = "File System", .id = cmd(m[1]), .arg = "/", .nav = App.filingNav(a, m[1], "/"), .icon = app.icons.get("drive-harddisk", 32) },
                }) catch &.{};
                items.append(a, .{ .label = m[0], .sub = places }) catch {};
            }
        }
        app.menus.open(w.surface, .{ .anchor = .{ x, y, 1, 1 } }, items.items, 0, null, w.target());
    }

    /// The window's own menu, NeXT style: what to make, how to show the
    /// folder, and where to go.
    fn windowMenu(w: *FolderWindow, x: i32, y: i32) void {
        const app = w.app;
        const f = w.folder;
        const a = app.menus.alloc();
        app.menus.close();
        const v = w.state.view;
        var items: std.ArrayList(menu.Item) = .empty;
        const sep: menu.Item = .{ .separator = true };
        const plain = !f.disks and !w.isTrash();
        // Tracker's order first: what to empty, what to put here, then
        // arranging and selecting. How to show the folder and where to
        // go follow. Twenty rows fit before the menu scrolls.
        if (w.isTrash()) {
            items.append(a, .{ .label = "Empty Trash", .id = cmd(.empty_trash), .enabled = !app.trash.isEmpty() }) catch {};
            items.append(a, sep) catch {};
        }
        if (plain) {
            items.append(a, .{ .label = "New Folder", .key = "Ctrl+N", .id = cmd(.new_folder) }) catch {};
            if (app.templates) |t| items.append(a, .{ .label = "New from Template", .sub = templateItems(app, a, t) }) catch {};
            items.append(a, sep) catch {};
            items.append(a, .{ .label = "Paste", .key = "Ctrl+V", .id = cmd(.paste), .enabled = app.canPaste() }) catch {};
            items.append(a, sep) catch {};
        }
        // Tracker's Arrange By ends with Clean Up; the Disks window,
        // which has no order to choose, keeps them in the menu itself.
        var aligning: std.ArrayList(menu.Item) = .empty;
        if (v != .list) {
            aligning.append(a, .{ .label = "Clean Up", .key = "Ctrl+K", .id = cmd(.clean_up) }) catch {};
            aligning.append(a, .{ .label = "Keep Aligned", .id = cmd(.keep_aligned), .check = w.state.aligned }) catch {};
        }
        if (!f.disks) {
            const k = w.sort.key;
            var sorts: std.ArrayList(menu.Item) = .empty;
            sorts.appendSlice(a, &.{
                .{ .label = "Name", .id = cmd(.sort_name), .check = k == .name },
                .{ .label = "Size", .id = cmd(.sort_size), .check = k == .size },
                .{ .label = "Modified", .id = cmd(.sort_modified), .check = k == .modified },
                .{ .label = "Kind", .id = cmd(.sort_kind), .check = k == .kind },
                sep,
                .{ .label = "Reverse Order", .id = cmd(.sort_reverse), .check = w.sort.descending },
            }) catch {};
            if (aligning.items.len > 0) {
                sorts.append(a, sep) catch {};
                sorts.appendSlice(a, aligning.items) catch {};
            }
            items.append(a, .{ .label = "Arrange By", .sub = sorts.items }) catch {};
        }
        items.append(a, .{ .label = "Select\u{2026}", .key = "Shift+Ctrl+A", .id = cmd(.select_matching) }) catch {};
        items.append(a, .{ .label = "Select All", .key = "Ctrl+A", .id = cmd(.select_all) }) catch {};
        items.append(a, .{ .label = "Invert Selection", .key = "Shift+Ctrl+I", .id = cmd(.invert_selection) }) catch {};
        items.append(a, sep) catch {};
        const views = a.dupe(menu.Item, &.{
            .{ .label = "Icons", .key = "Ctrl+1", .id = cmd(.view_icons), .check = v == .icons },
            .{ .label = "Mini Icons", .key = "Ctrl+2", .id = cmd(.view_mini), .check = v == .mini },
            .{ .label = "List", .key = "Ctrl+3", .id = cmd(.view_list), .check = v == .list },
        }) catch &.{};
        items.append(a, .{ .label = "View", .sub = views }) catch {};
        if (!f.disks) items.append(a, .{ .label = "Show Hidden Files", .key = "Ctrl+H", .id = cmd(.toggle_hidden), .check = f.show_hidden }) catch {};
        if (f.disks) items.appendSlice(a, aligning.items) catch {};
        items.append(a, .{ .label = "Resize to Fit", .key = "Ctrl+Y", .id = cmd(.resize_to_fit) }) catch {};
        items.append(a, sep) catch {};
        if (!f.disks) items.append(a, .{ .label = "Open Parent", .key = "Ctrl+Up", .id = cmd(.open_parent) }) catch {};
        const go = a.dupe(menu.Item, &.{
            .{ .label = "Disks", .id = cmd(.open_disks) },
            .{ .label = "Home", .id = cmd(.open_path), .arg = app.home, .nav = app.home },
            .{ .label = "File System", .id = cmd(.open_path), .arg = "/", .nav = "/" },
            .{ .label = "Trash", .id = cmd(.open_path), .arg = app.trash_files },
        }) catch &.{};
        items.append(a, .{ .label = "Go", .sub = go }) catch {};
        items.append(a, .{ .label = "Open Terminal Here", .key = "Ctrl+R", .id = cmd(.terminal) }) catch {};
        if (!f.disks) items.append(a, .{ .label = "Folder Info", .id = cmd(.folder_info) }) catch {};
        app.menus.open(w.surface, .{ .anchor = .{ x, y, 1, 1 } }, items.items, 0, null, w.target());
    }

    /// The menu under the path button: the folder's parents, each
    /// cascading into its contents, as Tracker's window title does.
    fn openPathMenu(w: *FolderWindow, g: Geometry) void {
        const app = w.app;
        const a = app.menus.alloc();
        app.menus.close();
        var items: std.ArrayList(menu.Item) = .empty;
        if (!w.folder.disks) {
            var p: []const u8 = w.folder.path;
            while (true) {
                const label = if (std.mem.eql(u8, p, "/")) "File System" else if (std.mem.eql(u8, p, app.home)) "Home" else std.fs.path.basename(p);
                const pz = a.dupe(u8, p) catch break;
                items.append(a, .{ .label = label, .id = cmd(.open_path), .arg = pz, .nav = pz, .icon = app.folderIcon(p, 32) }) catch {};
                p = std.fs.path.dirname(p) orelse break;
            }
        }
        items.append(a, .{ .label = "Disks", .id = cmd(.open_disks), .icon = app.icons.get("drive-harddisk", 32) }) catch {};
        const pb = g.path_button;
        app.menus.open(w.surface, .{ .anchor = .{ pb.x, pb.y + pb.h, pb.w, 1 } }, items.items, pb.w, null, .{ .ctx = w, .choose = pathChosen, .dismissed = pathDismissed });
        // The button shows pushed until the menu closes.
        if (app.menus.isOpen()) {
            w.path_menu_open = true;
            w.surface.redraw();
        }
    }

    fn pathChosen(ctx: *anyopaque, id: usize, arg: ?[]const u8) void {
        pathDismissed(ctx);
        runCmd(ctx, id, arg);
    }

    /// Lets the path button up once its menu closes.
    fn pathDismissed(ctx: *anyopaque) void {
        const w: *FolderWindow = @ptrCast(@alignCast(ctx));
        if (!w.app.windowAlive(w)) return;
        w.path_menu_open = false;
        w.surface.redraw();
    }
};

/// The Templates folder's files, for New from Template.
fn templateItems(app: *App, a: std.mem.Allocator, dir: []const u8) []const menu.Item {
    var items: std.ArrayList(menu.Item) = .empty;
    const z = a.dupeSentinel(u8, dir, 0) catch return &.{};
    const dh = c.opendir(z.ptr) orelse return &.{};
    defer _ = c.closedir(dh);
    while (c.readdir(dh)) |de| {
        const name = std.mem.span(@as([*:0]const u8, @ptrCast(&de.*.d_name)));
        if (name.len == 0 or name[0] == '.') continue;
        var pb: [std.fs.max_path_bytes]u8 = undefined;
        const full = a.dupeSentinel(u8, ops.join(&pb, dir, name), 0) catch continue;
        const m = app.db.byName(name) orelse mime_mod.plain;
        items.append(a, .{ .label = a.dupe(u8, name) catch continue, .id = cmd(.new_from_template), .arg = full, .icon = app.icons.forMime(&app.db, m, 32) }) catch {};
    }
    if (items.items.len == 0) items.append(a, .{ .label = "(no templates)", .enabled = false }) catch {};
    return items.items;
}

fn intersects(r: Rect, x0: i32, y0: i32, x1: i32, y1: i32) bool {
    return r.x < x1 and r.x + r.w > x0 and r.y < y1 and r.y + r.h > y0;
}

/// Fills the part of a rectangle inside `clip`.
fn fillIn(cv: ui.Canvas, clip: Rect, x: i32, y: i32, w: i32, h: i32, col: Rgb) void {
    const x0 = @max(x, clip.x);
    const y0 = @max(y, clip.y);
    const x1 = @min(x + w, clip.x + clip.w);
    const y1 = @min(y + h, clip.y + clip.h);
    if (x1 > x0 and y1 > y0) cv.fill(.{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 }, col);
}
