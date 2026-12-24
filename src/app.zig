//! The file manager as a whole: the shared services (types, icons,
//! applications, thumbnails, the Trash, the menus), every folder's window,
//! the panels, and what crosses windows: opening things, file jobs, the
//! clipboard and dragging. As in Tracker, a folder has one window: opening
//! it again brings that window forward.

const std = @import("std");
const c = @import("c");
const toolkit = @import("toolkit");
const raster = toolkit.raster;
const xdgmenu = toolkit.xdgmenu;
const display = toolkit.client;
const Style = @import("style.zig").Style;
const mime_mod = @import("mime.zig");
const icons_mod = @import("icons.zig");
const apps_mod = @import("apps.zig");
const folder_mod = @import("folder.zig");
const Folder = folder_mod.Folder;
const Entry = folder_mod.Entry;
const state_mod = @import("state.zig");
const ops = @import("ops.zig");
const menu = toolkit.menu;
const thumbs_mod = toolkit.raster.thumbnails;
const FolderWindow = @import("window.zig").FolderWindow;
const panels = @import("panels.zig");
const udisks_mod = @import("udisks.zig");

const gpa = std.heap.c_allocator;
const log = std.log.scoped(.app);

/// What menu entries and shortcuts do.
pub const Cmd = enum(u32) {
    none = 0,
    open,
    open_and_close,
    open_path,
    open_with,
    get_info,
    folder_info,
    rename,
    duplicate,
    make_link,
    cut,
    copy,
    paste,
    paste_into,
    trash,
    delete,
    restore,
    empty_trash,
    unmount,
    mount,
    eject,
    power_off,
    new_folder,
    new_from_template,
    view_icons,
    view_mini,
    view_list,
    toggle_hidden,
    sort_name,
    sort_size,
    sort_modified,
    sort_kind,
    sort_reverse,
    clean_up,
    keep_aligned,
    select_all,
    select_matching,
    invert_selection,
    resize_to_fit,
    move_to,
    copy_to,
    link_to,
    drop_move,
    drop_copy,
    drop_link,
    open_parent,
    open_disks,
    terminal,
    close,
    quit,
    set_default,
};

pub fn cmd(x: Cmd) u32 {
    return @backingInt(x);
}

/// The file manager's own drag: what is dragged and from where.
pub const Drag = struct {
    origin: *FolderWindow,
    paths: std.ArrayList([:0]u8) = .empty,
    /// Where the press was, in the origin's content coordinates.
    press: [2]i32,
    /// Dragged with the right button: a drop asks what to do.
    secondary: bool,
};

/// A right-button drop waiting on its menu: what to file, and where.
const PendingDrop = struct {
    paths: std.ArrayList([]const u8) = .empty,
    dest: []const u8,
};

const Special = struct { path: []const u8, icon: []const u8 };

pub const App = struct {
    io: std.Io,
    env: *const std.process.Environ.Map,
    home: []const u8,
    disp: *display.Display,
    style: *Style,
    db: mime_mod.Db,
    icons: icons_mod.Icons,
    apps: apps_mod.Apps,
    thumbs: thumbs_mod.Thumbs = undefined,
    states: state_mod.Store,
    trash: ops.Trash,
    menus: menu.Menus,
    windows: std.ArrayList(*FolderWindow) = .empty,
    panels: std.ArrayList(*panels.Panel) = .empty,
    /// Written by the worker threads (thumbnails, jobs, Get Info's sizes).
    wake_fd: i32,
    /// Ticks while jobs run, to show their progress.
    tick_fd: i32,
    ticking: bool = false,
    drag: ?Drag = null,
    /// Windows a drag sprang open, each from the one before or from a
    /// window not sprung; closed again when the drag leaves them or ends.
    sprung: std.ArrayList(*FolderWindow) = .empty,
    pending_drop: ?PendingDrop = null,
    /// Where the last moves went (owned, newest last), where a window
    /// whose folder moved looks for it.
    move_dests: std.ArrayList([]u8) = .empty,
    /// The XDG user directories and their icons.
    special: std.ArrayList(Special) = .empty,
    /// Folders' own icons from their .directory files, by path (both
    /// owned); null for a folder without one. Read again after a reload.
    folder_icons: std.StringHashMapUnmanaged(?[]u8) = .empty,
    templates: ?[]const u8 = null,
    /// The Trash's files folder, which its window shows.
    trash_files: [:0]u8,
    /// Darkened (selected) and faded (cut) copies of icons.
    shades: std.AutoHashMapUnmanaged(usize, *raster.Image) = .empty,
    /// The listening socket of the single instance, if any.
    listen_fd: i32 = -1,
    /// GTK's settings, watched to follow a change to the desktop's font.
    gtk: toolkit.gtk_settings.Watcher = .{},
    /// The disks and volumes, for the Disks windows.
    udisks: udisks_mod.Udisks = .{},

    pub fn create(io: std.Io, env: *const std.process.Environ.Map, home: []const u8) !*App {
        // Icons scaled so their transparent edges stay clean.
        display.image_cache.scaler = @import("icons.zig").scale;
        const disp = try display.Display.connect();
        // Windows are laid out for WINGs' 12 pixels and enlarged for a
        // larger font, the font making up the rest.
        const fonts = Style.desktopFont(io, env, home);
        disp.setZoom(fonts.zoom());
        const style = try Style.init(fonts.atZoom(disp.zoom));
        const app = try gpa.create(App);
        const trash = ops.Trash.init(env, home);
        var tb: [std.fs.max_path_bytes]u8 = undefined;
        app.* = .{
            .io = io,
            .env = env,
            .home = home,
            .disp = disp,
            .style = style,
            .db = .init(gpa),
            .icons = .init(io, env, home),
            .apps = .init(io, env, home),
            .states = .init(io, env, home),
            .trash = trash,
            .menus = .init(disp, &style.theme),
            .wake_fd = c.eventfd(0, c.EFD_CLOEXEC | c.EFD_NONBLOCK),
            .tick_fd = c.timerfd_create(c.CLOCK_MONOTONIC, c.TFD_CLOEXEC | c.TFD_NONBLOCK),
            .trash_files = try gpa.dupeSentinel(u8, trash.filesDir(&tb), 0),
        };
        state_mod.makePath(app.trash_files);
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        app.db.load(io, try mime_mod.Db.standardDirs(arena.allocator(), env, home));
        app.thumbs.init(app.wake_fd, env, home, .{ .load = loadThumbnail });
        app.menus.nav = .{ .ctx = app, .f = navItems };
        app.loadUserDirs();
        disp.watch(app.wake_fd, app, onWake);
        disp.watch(app.tick_fd, app, onTick);
        app.gtk = .init(gpa, io, env, home);
        if (app.gtk.fd >= 0) disp.watch(app.gtk.fd, app, onGtkSettings);
        app.udisks.connect(app);
        if (app.udisks.fd >= 0) disp.watch(app.udisks.fd, app, onUdisks);
        return app;
    }

    /// GTK's settings changed: when the font did, every window and panel
    /// is drawn and laid out in the new one at once, as GTK programs do.
    fn onGtkSettings(ctx: *anyopaque, _: i32) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        if (!app.gtk.changed(gpa, app.io, app.env, app.home)) return;
        const fonts = Style.desktopFont(app.io, app.env, app.home);
        app.disp.setZoom(fonts.zoom());
        app.style.reloadFonts(fonts.atZoom(app.disp.zoom)) catch return;
        const st = app.style;
        for (app.windows.items) |w| {
            w.cancelRename();
            // Cells and names are measured in the font.
            w.layout_dirty = true;
        }
        for (app.panels.items) |p| p.ui.theme.setFonts(st.lib, st.config) catch {};
        app.disp.redrawAll();
    }

    /// Saves every window's state before the program ends.
    pub fn shutdown(app: *App) void {
        while (app.windows.items.len > 0) app.windows.items[0].close();
    }

    // ---- windows ----

    pub fn windowFor(app: *App, path: []const u8) ?*FolderWindow {
        for (app.windows.items) |w| if (std.mem.eql(u8, w.folder.path, path)) return w;
        return null;
    }

    pub fn windowAlive(app: *App, w: *const FolderWindow) bool {
        for (app.windows.items) |x| if (x == w) return true;
        return false;
    }

    /// The window of the folder at `path`, brought forward when it is open
    /// already, else opened.
    pub fn openFolder(app: *App, path_in: []const u8) ?*FolderWindow {
        var rbuf: [std.fs.max_path_bytes]u8 = undefined;
        const path = if (std.mem.eql(u8, path_in, Folder.disks_path)) path_in else realPath(path_in, &rbuf);
        if (app.windowFor(path)) |w| {
            app.disp.activate(w.surface);
            return w;
        }
        const w = FolderWindow.create(app, path) catch |e| {
            var mb: [512]u8 = undefined;
            app.alert("Cannot Open Folder", std.fmt.bufPrint(&mb, "\u{201c}{s}\u{201d} cannot be opened: {t}.", .{ std.fs.path.basename(path), e }) catch "The folder cannot be opened.");
            return null;
        };
        app.windows.append(gpa, w) catch {};
        return w;
    }

    /// Called by a window as it closes.
    pub fn windowClosed(app: *App, w: *FolderWindow) void {
        for (app.windows.items, 0..) |x, i| if (x == w) {
            _ = app.windows.orderedRemove(i);
            break;
        };
        for (app.sprung.items, 0..) |x, i| if (x == w) {
            _ = app.sprung.swapRemove(i);
            break;
        };
        if (app.drag) |d| if (d.origin == w) app.endDrag();
        app.maybeQuit();
    }

    /// Ends the program once nothing is left open or running.
    pub fn maybeQuit(app: *App) void {
        if (app.windows.items.len > 0) return;
        for (app.panels.items) |p| if (p.surface != null or p.data == .job) return;
        app.disp.quit();
    }

    /// Closes every window; the program ends when running jobs finish.
    pub fn quit(app: *App) void {
        app.menus.close();
        app.shutdown();
        var i: usize = 0;
        while (i < app.panels.items.len) {
            const p = app.panels.items[i];
            if (p.data != .job) {
                p.destroy();
            } else i += 1;
        }
        app.maybeQuit();
    }

    pub fn redrawAll(app: *App) void {
        for (app.windows.items) |w| w.surface.redraw();
    }

    /// The Disks windows show whether the Trash is full, and UDisks'
    /// volumes as they come, go, mount and unmount.
    pub fn refreshDisks(app: *App) void {
        for (app.windows.items) |w| if (w.folder.disks) w.reloadNow();
    }

    /// Opens the folder a drag rests on, so the drag can go on into it.
    /// A window it opens closes again when the drag ends; one open
    /// already only comes forward.
    pub fn springOpen(app: *App, path: []const u8) void {
        const n = app.windows.items.len;
        const w = app.openFolder(path) orelse return;
        if (app.windows.items.len > n) app.sprung.append(gpa, w) catch {};
    }

    pub fn isSprung(app: *const App, w: *const FolderWindow) bool {
        for (app.sprung.items) |x| if (x == w) return true;
        return false;
    }

    /// The drag went into `w`: it left the windows sprung after it, or all
    /// of them when `w` was not sprung, so they close.
    pub fn dragEntered(app: *App, w: *const FolderWindow) void {
        var keep: usize = 0;
        for (app.sprung.items, 0..) |x, i| if (x == w) {
            keep = i + 1;
            break;
        };
        for (app.sprung.items[keep..]) |x| x.closeLater();
        app.sprung.shrinkRetainingCapacity(keep);
    }

    /// Closes the windows a drag sprang open.
    pub fn closeSprung(app: *App) void {
        for (app.sprung.items) |w| w.closeLater();
        app.sprung.clearRetainingCapacity();
    }

    // ---- opening ----

    /// Opens a path given on the command line or from another instance:
    /// a folder in its window, a file shown selected in its folder's.
    pub fn openArg(app: *App, path: []const u8) void {
        if (std.mem.eql(u8, path, Folder.disks_path)) {
            _ = app.openFolder(path);
            return;
        }
        var zb: [std.fs.max_path_bytes]u8 = undefined;
        const z = std.fmt.bufPrintSentinel(&zb, "{s}", .{path}, 0) catch return;
        if (ops.isDirectory(z)) {
            _ = app.openFolder(path);
            return;
        }
        if (!ops.exists(z)) {
            std.debug.print("waystep-file-manager: {s} does not exist\n", .{path});
            return;
        }
        const w = app.openFolder(std.fs.path.dirname(path) orelse "/") orelse return;
        w.selectOnlyName(std.fs.path.basename(path));
    }

    /// Opens a folder in its window, or a file with its application.
    pub fn openPath(app: *App, path: []const u8) void {
        var zb: [std.fs.max_path_bytes]u8 = undefined;
        const z = std.fmt.bufPrintSentinel(&zb, "{s}", .{path}, 0) catch return;
        if (ops.isDirectory(z)) {
            _ = app.openFolder(path);
        } else app.openFile(z, null);
    }

    pub fn typeOf(app: *App, path: [:0]const u8) []const u8 {
        if (ops.isDirectory(path)) return mime_mod.directory;
        return app.db.byName(std.fs.path.basename(path)) orelse app.db.byContent(path) orelse mime_mod.unknown;
    }

    /// Opens a file with its default application: a desktop entry runs, a
    /// program without one runs itself.
    pub fn openFile(app: *App, path: [:0]const u8, mime_in: ?[]const u8) void {
        const mime = mime_in orelse app.typeOf(path);
        const dir = std.fs.path.dirname(path);
        if (std.mem.endsWith(u8, path, ".desktop")) {
            if (runDesktopFile(app, path)) return;
        }
        var st: c.struct_stat = undefined;
        const executable = c.stat(path.ptr, &st) == 0 and st.st_mode & 0o111 != 0;
        if (executable and (app.db.isA(mime, "application/x-executable") or app.db.isA(mime, "application/x-pie-executable") or app.db.isA(mime, "application/x-shellscript"))) {
            apps_mod.spawn(&.{path}, dir);
            return;
        }
        if (app.apps.defaultFor(&app.db, mime)) |a| {
            app.apps.launch(a, &.{path}, dir);
            return;
        }
        var mb: [600]u8 = undefined;
        const kind = app.db.comment(app.io, mime) orelse mime;
        app.alert("No Application", std.fmt.bufPrint(&mb, "There is no application set to open \u{201c}{s}\u{201d} ({s}). Choose one with Open With in its menu.", .{ std.fs.path.basename(path), kind }) catch "There is no application for this file.");
    }

    fn runDesktopFile(app: *App, path: [:0]const u8) bool {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const data = std.Io.Dir.cwd().readFileAlloc(app.io, path, a, .limited(1 << 20)) catch return false;
        const e = (xdgmenu.parse(a, data, xdgmenu.Locale.fromEnv(app.env)) catch return false) orelse return false;
        if (!std.mem.eql(u8, e.type, "Application")) return false;
        const sh = (xdgmenu.shellCommand(a, e, path, null) catch return false) orelse return false;
        apps_mod.spawnShell(sh, app.home);
        return true;
    }

    /// Opens the user's terminal in `dir`.
    pub fn terminal(app: *App, dir: []const u8) void {
        _ = app;
        apps_mod.spawnShell("command -v waystep-default >/dev/null && exec waystep-default terminal; exec ${TERMINAL:-xterm}", dir);
    }

    // ---- icons ----

    fn loadUserDirs(app: *App) void {
        app.special.append(gpa, .{ .path = app.home, .icon = "user-home" }) catch {};
        var pb: [std.fs.max_path_bytes]u8 = undefined;
        const cfg = if (app.env.get("XDG_CONFIG_HOME")) |x| (if (x.len > 0) x else null) else null;
        const file = if (cfg) |x| std.fmt.bufPrint(&pb, "{s}/user-dirs.dirs", .{x}) catch return else std.fmt.bufPrint(&pb, "{s}/.config/user-dirs.dirs", .{app.home}) catch return;
        const data = std.Io.Dir.cwd().readFileAlloc(app.io, file, gpa, .limited(1 << 16)) catch {
            // Without the file, the folders Qt falls back to.
            const defaults = [_]struct { []const u8, []const u8 }{
                .{ "/Desktop", "user-desktop" },       .{ "/Downloads", "folder-download" },
                .{ "/Documents", "folder-documents" }, .{ "/Music", "folder-music" },
                .{ "/Pictures", "folder-pictures" },   .{ "/Videos", "folder-videos" },
            };
            for (defaults) |d| {
                const full = std.mem.concat(gpa, u8, &.{ app.home, d[0] }) catch continue;
                app.special.append(gpa, .{ .path = full, .icon = d[1] }) catch {};
            }
            return;
        };
        defer gpa.free(data);
        const names = [_]struct { []const u8, []const u8 }{
            .{ "DESKTOP", "user-desktop" },       .{ "DOWNLOAD", "folder-download" },
            .{ "TEMPLATES", "folder-templates" }, .{ "PUBLICSHARE", "folder-publicshare" },
            .{ "DOCUMENTS", "folder-documents" }, .{ "MUSIC", "folder-music" },
            .{ "PICTURES", "folder-pictures" },   .{ "VIDEOS", "folder-videos" },
        };
        var lines = std.mem.splitScalar(u8, data, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            if (!std.mem.startsWith(u8, line, "XDG_")) continue;
            const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
            const key = line[4..eq];
            var v = std.mem.trim(u8, line[eq + 1 ..], "\"");
            var full: []u8 = undefined;
            if (std.mem.startsWith(u8, v, "$HOME")) {
                v = v[5..];
                full = std.mem.concat(gpa, u8, &.{ app.home, v }) catch continue;
            } else full = gpa.dupe(u8, v) catch continue;
            if (std.mem.eql(u8, std.mem.trimEnd(u8, full, "/"), app.home)) continue;
            for (names) |n| if (key.len == n[0].len + 4 and std.mem.startsWith(u8, key, n[0]) and std.mem.endsWith(u8, key, "_DIR")) {
                app.special.append(gpa, .{ .path = full, .icon = n[1] }) catch {};
                if (std.mem.eql(u8, n[0], "TEMPLATES")) app.templates = full;
                break;
            };
        }
    }

    /// The icon of an entry at `px` device pixels.
    pub fn iconFor(app: *App, f: *const Folder, e: *const Entry, px: u32) *raster.Image {
        if (e.icon) |n| if (app.icons.get(n, px)) |img| return img;
        if (e.isDir()) {
            var buf: [std.fs.max_path_bytes]u8 = undefined;
            return app.folderIcon(e.path(f, &buf), px);
        }
        const m = e.mime orelse mime_mod.unknown;
        if (e.executable() and (std.mem.eql(u8, m, mime_mod.unknown) or app.db.isA(m, "application/x-executable"))) {
            if (app.icons.get("application-x-executable", px)) |img| return img;
        }
        return app.icons.forMime(&app.db, m, px);
    }

    pub fn folderIcon(app: *App, path: []const u8, px: u32) *raster.Image {
        if (std.mem.eql(u8, path, app.trash_files)) {
            if (app.icons.get(if (app.trash.isEmpty()) "user-trash" else "user-trash-full", px)) |img| return img;
        }
        if (app.customIcon(path)) |n| if (app.icons.get(n, px)) |img| return img;
        for (app.special.items) |s| if (std.mem.eql(u8, s.path, path)) {
            if (app.icons.get(s.icon, px)) |img| return img;
        };
        return app.icons.get("folder", px) orelse app.icons.forMime(&app.db, mime_mod.directory, px);
    }

    /// The icon the folder at `path` was given, as Dolphin keeps it: the
    /// Icon key of its .directory file, an icon name or a picture's path.
    pub fn customIcon(app: *App, path: []const u8) ?[]const u8 {
        if (app.folder_icons.get(path)) |v| return v;
        var pb: [std.fs.max_path_bytes]u8 = undefined;
        const file = std.fmt.bufPrint(&pb, "{s}/.directory", .{path}) catch return null;
        const icon: ?[]u8 = blk: {
            const data = std.Io.Dir.cwd().readFileAlloc(app.io, file, gpa, .limited(1 << 16)) catch break :blk null;
            defer gpa.free(data);
            const v = icons_mod.iniValue(data, "Desktop Entry", "Icon") orelse break :blk null;
            if (v.len == 0) break :blk null;
            break :blk gpa.dupe(u8, v) catch null;
        };
        const key = gpa.dupe(u8, path) catch return icon;
        app.folder_icons.put(gpa, key, icon) catch gpa.free(key);
        return icon;
    }

    /// Forgets the folders' icons, so they are read again.
    pub fn forgetFolderIcons(app: *App) void {
        var it = app.folder_icons.iterator();
        while (it.next()) |kv| {
            gpa.free(kv.key_ptr.*);
            if (kv.value_ptr.*) |v| gpa.free(v);
        }
        app.folder_icons.clearRetainingCapacity();
    }

    /// Gives the folder at `path` the icon `icon` (null for its usual one)
    /// in its .directory file, keeping what else the file holds, and
    /// removing the file when nothing else is left. Says why it cannot.
    pub fn setFolderIcon(app: *App, path: []const u8, icon: ?[]const u8) void {
        var pb: [std.fs.max_path_bytes]u8 = undefined;
        const file = std.fmt.bufPrintSentinel(&pb, "{s}/.directory", .{path}, 0) catch return;
        const old = std.Io.Dir.cwd().readFileAlloc(app.io, file, gpa, .limited(1 << 16)) catch "";
        defer if (old.len > 0) gpa.free(old);
        const new = icons_mod.withIniValue(gpa, old, "Desktop Entry", "Icon", icon) catch return;
        defer gpa.free(new);
        // Only group headings left: the file has nothing to keep.
        var lines = std.mem.tokenizeAny(u8, new, "\r\n");
        const empty = while (lines.next()) |l| {
            if (std.mem.indexOfScalar(u8, l, '=') != null) break false;
        } else true;
        const ok = if (empty)
            c.unlink(file.ptr) == 0 or std.c._errno().* == @intFromEnum(std.c.E.NOENT)
        else blk: {
            const fd = c.open(file.ptr, c.O_WRONLY | c.O_CREAT | c.O_TRUNC | c.O_CLOEXEC, @as(c_uint, 0o644));
            if (fd < 0) break :blk false;
            const n = c.write(fd, new.ptr, new.len);
            const err = std.c._errno().*;
            _ = c.close(fd);
            std.c._errno().* = err;
            break :blk n == @as(isize, @intCast(new.len));
        };
        if (!ok) {
            var mb: [600]u8 = undefined;
            app.alert("Cannot Change Icon", std.fmt.bufPrint(&mb, "The icon of \u{201c}{s}\u{201d} cannot be changed: {s}.", .{ std.fs.path.basename(path), std.mem.span(c.strerror(std.c._errno().*)) }) catch "The icon cannot be changed.");
        }
        app.forgetFolderIcons();
        app.redrawAll();
    }

    /// The icon of the file at `path` for a menu, 16 pixels at scale 2.
    fn smallIcon(app: *App, path: [:0]const u8, is_dir: bool) *raster.Image {
        if (is_dir) return app.folderIcon(path, 32);
        const m = app.db.byName(std.fs.path.basename(path)) orelse mime_mod.unknown;
        return app.icons.forMime(&app.db, m, 32);
    }

    /// `img` darkened, as a selected icon shows, or faded, as a cut one.
    pub fn shaded(app: *App, img: *raster.Image, dark: bool) *raster.Image {
        const key = @intFromPtr(img) | @intFromBool(dark);
        if (app.shades.get(key)) |s| return s;
        const s = raster.cloneImage(img) catch return img;
        const ch = s.channels();
        const px = s.pixels();
        var i: usize = 0;
        while (i < px.len) : (i += ch) {
            if (dark) {
                for (0..3) |k| px[i + k] = @intCast(@as(u32, px[i + k]) * 55 / 100);
            } else {
                for (0..3) |k| px[i + k] = @intCast(@as(u32, px[i + k]) + (255 - @as(u32, px[i + k])) / 2);
                if (ch == 4) px[i + 3] /= 2;
            }
        }
        app.shades.put(gpa, key, s) catch {};
        return s;
    }

    /// The thumbnail of a picture, once made.
    pub fn thumbFor(app: *App, path: []const u8, mtime: i64) ?*raster.Image {
        return app.thumbs.get(path, mtime);
    }

    /// A picture for a thumbnail, through gdk-pixbuf, which reads more
    /// kinds than the toolkit.
    fn loadThumbnail(path: [:0]const u8, max: u32) ?*raster.Image {
        var w: c_int = 0;
        var h: c_int = 0;
        const data = c.fm_image_load_scaled(path.ptr, @intCast(max), @intCast(max), &w, &h) orelse return null;
        return icons_mod.fromRgba(data, @intCast(w), @intCast(h));
    }

    // ---- navigation menus ----

    /// A `nav` path for Move To, Copy To or Create Link In: the folder's
    /// path after a letter for the command, as real paths start with "/".
    pub fn filingNav(arena: std.mem.Allocator, which: Cmd, path: []const u8) []const u8 {
        const tag: u8 = switch (which) {
            .move_to => 'm',
            .copy_to => 'c',
            else => 'l',
        };
        return std.mem.concat(arena, u8, &.{ &.{tag}, path }) catch path;
    }

    /// A folder's contents as menu entries, folders first, each folder
    /// cascading into its own: Tracker's navigation menus. A path from
    /// `filingNav` lists only the folders, and choosing one files the
    /// selection there.
    fn navItems(ctx: *anyopaque, arena: std.mem.Allocator, nav: []const u8) []const menu.Item {
        const app: *App = @ptrCast(@alignCast(ctx));
        if (nav.len == 0) return &.{};
        const filing: ?Cmd = switch (nav[0]) {
            'm' => .move_to,
            'c' => .copy_to,
            'l' => .link_to,
            else => null,
        };
        const path = if (filing != null) nav[1..] else nav;
        const z = arena.dupeSentinel(u8, path, 0) catch return &.{};
        const dh = c.opendir(z.ptr) orelse return &.{};
        defer _ = c.closedir(dh);
        const Found = struct { name: []const u8, dir: bool };
        var found: std.ArrayList(Found) = .empty;
        while (c.readdir(dh)) |de| {
            const name = std.mem.span(@as([*:0]const u8, @ptrCast(&de.*.d_name)));
            if (name.len == 0 or name[0] == '.') continue;
            var pb: [std.fs.max_path_bytes]u8 = undefined;
            const full = ops.join(&pb, path, name);
            const dir = ops.isDirectory(full);
            if (filing != null and !dir) continue;
            found.append(arena, .{ .name = arena.dupe(u8, name) catch continue, .dir = dir }) catch {};
        }
        std.mem.sort(Found, found.items, {}, struct {
            fn f(_: void, a: Found, b: Found) bool {
                if (a.dir != b.dir) return a.dir;
                return folder_mod.naturalLess(a.name, b.name);
            }
        }.f);
        const limit = 300;
        var items: std.ArrayList(menu.Item) = .empty;
        for (found.items[0..@min(found.items.len, limit)]) |f| {
            var pb: [std.fs.max_path_bytes]u8 = undefined;
            const full = arena.dupeSentinel(u8, ops.join(&pb, path, f.name), 0) catch continue;
            items.append(arena, .{
                .label = f.name,
                .id = cmd(filing orelse .open_path),
                .arg = full,
                .nav = if (filing) |w| filingNav(arena, w, full) else if (f.dir) full else null,
                .icon = app.smallIcon(full, f.dir),
            }) catch {};
        }
        if (filing != null and items.items.len == 0) items.append(arena, .{ .label = "(no folders)", .enabled = false }) catch {};
        if (filing == null and found.items.len > limit) items.append(arena, .{ .label = "More\u{2026}", .id = cmd(.open_path), .arg = path }) catch {};
        return items.items;
    }

    /// The applications for "Open With > Other", by first letter.
    pub fn otherApps(app: *App, arena: std.mem.Allocator) []const menu.Item {
        const all = app.apps.all();
        defer gpa.free(all);
        var groups: std.ArrayList(menu.Item) = .empty;
        var i: usize = 0;
        while (i < all.len) {
            const letter = std.ascii.toUpper(all[i].name[0]);
            var sub: std.ArrayList(menu.Item) = .empty;
            while (i < all.len and std.ascii.toUpper(all[i].name[0]) == letter) : (i += 1) {
                const a = all[i];
                if (std.mem.eql(u8, a.id, apps_mod.self_id)) continue;
                sub.append(arena, .{ .label = a.name, .id = cmd(.open_with), .arg = a.id, .icon = if (a.icon) |n| app.appIcon(n) else null }) catch {};
            }
            if (sub.items.len == 0) continue;
            const label = arena.dupe(u8, &.{letter}) catch continue;
            groups.append(arena, .{ .label = label, .sub = sub.items }) catch {};
        }
        return groups.items;
    }

    /// An application's icon for a menu.
    pub fn appIcon(app: *App, name: []const u8) ?*raster.Image {
        if (name.len > 0 and name[0] == '/') return null;
        return app.icons.get(name, 32);
    }

    // ---- jobs ----

    pub fn startJob(app: *App, kind: ops.Kind, sources: []const []const u8, dest: ?[]const u8) void {
        if (sources.len == 0) return;
        if (kind == .move) if (dest) |d| {
            if (app.move_dests.items.len == 8) gpa.free(app.move_dests.orderedRemove(0));
            if (gpa.dupe(u8, d)) |x| app.move_dests.append(gpa, x) catch gpa.free(x) else |_| {}
        };
        const j = ops.Job.create(kind, sources, dest, app.trash, app.wake_fd) catch return;
        j.start() catch {
            j.destroy();
            return;
        };
        panels.addJob(app, j);
        app.tick(true);
    }

    /// The folder of `w` is no longer at its path. When it was renamed, or
    /// moved where it can be found (see `Folder.findMoved`), and not to a
    /// Trash, the window and those of the folders inside it follow it, and
    /// true is returned.
    pub fn followMoved(app: *App, w: *FolderWindow) bool {
        var places: std.ArrayList([]const u8) = .empty;
        defer places.deinit(gpa);
        places.append(gpa, std.fs.path.dirname(w.folder.path) orelse return false) catch return false;
        for (app.windows.items) |x| if (x != w and !x.folder.disks) places.append(gpa, x.folder.path) catch {};
        var i = app.move_dests.items.len;
        while (i > 0) : (i -= 1) places.append(gpa, app.move_dests.items[i - 1]) catch {};
        var nb: [std.fs.max_path_bytes]u8 = undefined;
        const now = w.folder.findMoved(places.items, &nb) orelse return false;
        if (ops.isWithin(now, app.trash_files) or std.mem.indexOf(u8, now, "/.Trash-") != null) return false;
        var ob: [std.fs.max_path_bytes]u8 = undefined;
        app.folderMoved(std.fmt.bufPrint(&ob, "{s}", .{w.folder.path}) catch return false, now);
        return true;
    }

    /// The folder at `old` is now at `new`: the windows of it and of the
    /// folders in it show their new paths, and their saved states go with
    /// them.
    pub fn folderMoved(app: *App, old: []const u8, new: []const u8) void {
        app.states.moveTree(old, new);
        for (app.windows.items) |x| {
            if (x.folder.disks or !ops.isWithin(x.folder.path, old)) continue;
            var pb: [std.fs.max_path_bytes]u8 = undefined;
            const p = std.fmt.bufPrint(&pb, "{s}{s}", .{ new, x.folder.path[old.len..] }) catch continue;
            x.folder.setPath(p) catch continue;
            x.retitle();
        }
    }

    /// A job ended: the items it made are selected in their folder's
    /// window, and the Disks windows show the Trash's new state.
    pub fn jobFinished(app: *App, j: *ops.Job) void {
        // The folders a move took keep their saved states; a window open
        // on one has followed it already.
        if (j.kind == .move) if (j.dest) |d| for (j.sources.items) |src| {
            if (ops.exists(src)) continue;
            var pb: [std.fs.max_path_bytes]u8 = undefined;
            const to = ops.join(&pb, d, std.fs.path.basename(src));
            if (ops.isDirectory(to)) app.states.moveTree(src, to);
        };
        if (j.dest) |d| if (app.windowFor(d)) |w| {
            if (j.made.items.len > 0) w.selectAfterReload(j.made.items);
        };
        if (j.kind == .duplicate or j.kind == .link) if (j.sources.items.len > 0) {
            if (app.windowFor(std.fs.path.dirname(j.sources.items[0]) orelse "/")) |w| w.selectAfterReload(j.made.items);
        };
        app.refreshDisks();
    }

    pub fn tick(app: *App, on: bool) void {
        if (on == app.ticking) return;
        app.ticking = on;
        var spec = std.mem.zeroes(c.struct_itimerspec);
        if (on) {
            spec.it_value.tv_nsec = 100_000_000;
            spec.it_interval.tv_nsec = 100_000_000;
        }
        _ = c.timerfd_settime(app.tick_fd, 0, &spec, null);
    }

    fn onWake(ctx: *anyopaque, fd: i32) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        var n: u64 = 0;
        _ = c.read(fd, &n, 8);
        app.udisks.ready();
        _ = panels.update(app);
        app.redrawAll();
    }

    /// UDisks sent something.
    fn onUdisks(ctx: *anyopaque, _: i32) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        app.udisks.ready();
    }

    fn onTick(ctx: *anyopaque, fd: i32) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        var n: u64 = 0;
        _ = c.read(fd, &n, 8);
        if (!panels.update(app)) app.tick(false);
    }

    /// Files dropped on `dest`: moved within a file system and copied
    /// across, as Tracker does, or as the modifiers ask; into the Trash
    /// when `dest` is it. A move chosen by name (`asked`), from Move To or
    /// a drop's menu, moves across file systems too.
    pub fn dropFiles(app: *App, paths: []const []const u8, dest: []const u8, action: display.Action, asked: bool) void {
        if (paths.len == 0) return;
        if (std.mem.eql(u8, dest, app.trash_files) or std.mem.eql(u8, dest, Folder.disks_path)) {
            if (std.mem.eql(u8, dest, app.trash_files)) app.startJob(.trash, paths, null);
            return;
        }
        var db: [std.fs.max_path_bytes]u8 = undefined;
        const destz = std.fmt.bufPrintSentinel(&db, "{s}", .{dest}, 0) catch return;
        const kind: ops.Kind = switch (action) {
            .none => return,
            .copy => .copy,
            .link => .link,
            .move => blk: {
                if (asked) break :blk .move;
                var a: c.struct_stat = undefined;
                var b: c.struct_stat = undefined;
                var sb: [std.fs.max_path_bytes]u8 = undefined;
                const src = std.fmt.bufPrintSentinel(&sb, "{s}", .{paths[0]}, 0) catch return;
                if (c.lstat(src.ptr, &a) == 0 and c.stat(destz.ptr, &b) == 0 and a.st_dev != b.st_dev) break :blk .copy;
                break :blk .move;
            },
        };
        // Moving items onto the folder they are in does nothing.
        if (kind == .move) {
            for (paths) |p| {
                if (!std.mem.eql(u8, std.fs.path.dirname(p) orelse "", dest)) break;
            } else return;
        }
        app.startJob(kind, paths, dest);
    }

    // ---- dragging ----

    pub fn beginDrag(app: *App, origin: *FolderWindow, paths: []const []const u8, icon: ?*raster.Image, press: [2]i32, secondary: bool) void {
        app.endDrag();
        // Windows an earlier drag from another program sprang open stay.
        app.sprung.clearRetainingCapacity();
        var d: Drag = .{ .origin = origin, .press = press, .secondary = secondary };
        for (paths) |p| d.paths.append(gpa, gpa.dupeSentinel(u8, p, 0) catch continue) catch {};
        app.drag = d;
        const uris = ops.uriList(paths);
        defer gpa.free(uris);
        const items = [_]display.PayloadItem{.{ .mime = "text/uri-list", .data = uris }};
        app.disp.startDrag(origin.surface, .{ .items = &items }, icon, .{ 48, 48 }, 24, 24, .{ .ctx = app, .f = onDragDone });
    }

    fn onDragDone(ctx: *anyopaque) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        app.endDrag();
        app.closeSprung();
        app.redrawAll();
    }

    /// A right-button drop on `w`: Tracker's menu of what to do with the
    /// files, at the drop.
    pub fn askDrop(app: *App, w: *FolderWindow, paths: []const []const u8, dest: []const u8, x: i32, y: i32) void {
        const a = app.menus.alloc();
        app.menus.close();
        app.clearPendingDrop();
        var pd: PendingDrop = .{ .dest = gpa.dupe(u8, dest) catch return };
        for (paths) |p| pd.paths.append(gpa, gpa.dupe(u8, p) catch continue) catch {};
        app.pending_drop = pd;
        // A window the drag sprang open stays while its menu is up.
        for (app.sprung.items, 0..) |x_, i| if (x_ == w) {
            _ = app.sprung.orderedRemove(i);
            break;
        };
        const items = a.dupe(menu.Item, &.{
            .{ .label = "Move Here", .id = cmd(.drop_move) },
            .{ .label = "Copy Here", .id = cmd(.drop_copy) },
            .{ .label = "Make Link Here", .id = cmd(.drop_link) },
            .{ .separator = true },
            .{ .label = "Cancel", .id = cmd(.none) },
        }) catch return;
        app.menus.open(w.surface, .{ .anchor = .{ x, y, 1, 1 } }, items, 0, null, .{ .ctx = app, .choose = dropChosen, .dismissed = dropDismissed });
    }

    fn dropChosen(ctx: *anyopaque, id: usize, _: ?[]const u8) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        defer app.clearPendingDrop();
        const pd = app.pending_drop orelse return;
        const action: display.Action = switch (@as(Cmd, @fromBackingInt(@intCast(id)))) {
            .drop_move => .move,
            .drop_copy => .copy,
            .drop_link => .link,
            else => return,
        };
        app.dropFiles(pd.paths.items, pd.dest, action, true);
    }

    fn dropDismissed(ctx: *anyopaque) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        app.clearPendingDrop();
    }

    fn clearPendingDrop(app: *App) void {
        var pd = app.pending_drop orelse return;
        for (pd.paths.items) |p| gpa.free(p);
        pd.paths.deinit(gpa);
        gpa.free(pd.dest);
        app.pending_drop = null;
    }

    fn endDrag(app: *App) void {
        if (app.drag) |*d| {
            for (d.paths.items) |p| gpa.free(p);
            d.paths.deinit(gpa);
        }
        app.drag = null;
    }

    // ---- the clipboard ----

    /// Puts `paths` on the clipboard, as GNOME's and KDE's file managers
    /// do, so they paste there too; cut ones show faded until pasted.
    pub fn setClipboard(app: *App, paths: []const []const u8, cut: bool) void {
        if (paths.len == 0) return;
        const uris = ops.uriList(paths);
        defer gpa.free(uris);
        var gnome: std.ArrayList(u8) = .empty;
        defer gnome.deinit(gpa);
        gnome.appendSlice(gpa, if (cut) "cut" else "copy") catch return;
        var it = std.mem.tokenizeAny(u8, uris, "\r\n");
        while (it.next()) |u| {
            gnome.append(gpa, '\n') catch return;
            gnome.appendSlice(gpa, u) catch return;
        }
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(gpa);
        for (paths, 0..) |p, i| {
            if (i > 0) text.append(gpa, '\n') catch return;
            text.appendSlice(gpa, p) catch return;
        }
        const items = [_]display.PayloadItem{
            .{ .mime = "x-special/gnome-copied-files", .data = gnome.items },
            .{ .mime = "text/uri-list", .data = uris },
            .{ .mime = "text/plain;charset=utf-8", .data = text.items },
            .{ .mime = "text/plain", .data = text.items },
        };
        app.disp.setSelection(.{ .items = &items });
        for (app.windows.items) |w| {
            for (w.folder.entries.items) |*e| {
                var pb: [std.fs.max_path_bytes]u8 = undefined;
                const p = e.path(w.folder, &pb);
                e.cut = false;
                if (cut) for (paths) |x| if (std.mem.eql(u8, x, p)) {
                    e.cut = true;
                };
            }
            w.surface.redraw();
        }
    }

    pub fn canPaste(app: *const App) bool {
        return app.disp.ownsSelection() or app.disp.selectionHas("text/uri-list") or app.disp.selectionHas("x-special/gnome-copied-files");
    }

    const PasteCtx = struct { app: *App, dest: [:0]u8, gnome: bool };

    /// Pastes the clipboard's files into `dest`: moved when they were cut.
    pub fn paste(app: *App, dest: []const u8) void {
        const gnome = app.disp.ownsSelection() or app.disp.selectionHas("x-special/gnome-copied-files");
        const ctx = gpa.create(PasteCtx) catch return;
        ctx.* = .{ .app = app, .dest = gpa.dupeSentinel(u8, dest, 0) catch return gpa.destroy(ctx), .gnome = gnome };
        app.disp.readSelection(if (gnome) "x-special/gnome-copied-files" else "text/uri-list", ctx, onPasteData);
    }

    fn onPasteData(ctx_: ?*anyopaque, data: []const u8) void {
        const ctx: *PasteCtx = @ptrCast(@alignCast(ctx_));
        defer {
            gpa.free(ctx.dest);
            gpa.destroy(ctx);
        }
        var body = data;
        var cut = false;
        if (ctx.gnome) {
            const nl = std.mem.indexOfScalar(u8, data, '\n') orelse data.len;
            cut = std.mem.eql(u8, std.mem.trim(u8, data[0..nl], " \r"), "cut");
            body = if (nl < data.len) data[nl + 1 ..] else "";
        }
        var paths = ops.parseUriList(body);
        defer {
            for (paths.items) |p| gpa.free(p);
            paths.deinit(gpa);
        }
        if (paths.items.len == 0) return;
        const list = gpa.alloc([]const u8, paths.items.len) catch return;
        defer gpa.free(list);
        for (paths.items, 0..) |p, i| list[i] = p;
        ctx.app.startJob(if (cut) .move else .copy, list, ctx.dest);
        if (cut) for (ctx.app.windows.items) |w| for (w.folder.entries.items) |*e| {
            e.cut = false;
        };
    }

    /// Empties the Trash, after asking.
    pub fn emptyTrash(app: *App) void {
        var list: std.ArrayList([]const u8) = .empty;
        defer {
            for (list.items) |p| gpa.free(p);
            list.deinit(gpa);
        }
        const dh = c.opendir(app.trash_files.ptr) orelse return;
        defer _ = c.closedir(dh);
        while (c.readdir(dh)) |de| {
            const name = std.mem.span(@as([*:0]const u8, @ptrCast(&de.*.d_name)));
            if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
            var pb: [std.fs.max_path_bytes]u8 = undefined;
            list.append(gpa, gpa.dupe(u8, ops.join(&pb, app.trash_files, name)) catch continue) catch {};
        }
        if (list.items.len == 0) return;
        var mb: [200]u8 = undefined;
        const msg = std.fmt.bufPrint(&mb, "Delete the {d} item{s} in the Trash for ever? They cannot be brought back.", .{ list.items.len, if (list.items.len == 1) "" else "s" }) catch "";
        panels.confirm(app, "Empty Trash", msg, "Empty Trash", .{ .kind = .empty_trash, .paths = list.items });
    }

    // ---- one file manager per session ----

    /// Where the running file manager listens for paths to open.
    fn socketPath(env: *const std.process.Environ.Map, buf: []u8) ?[:0]const u8 {
        const dir = env.get("XDG_RUNTIME_DIR") orelse return null;
        const display_name = env.get("WAYLAND_DISPLAY") orelse "wayland-0";
        return std.fmt.bufPrintSentinel(buf, "{s}/waystep-file-manager-{s}.sock", .{ dir, std.fs.path.basename(display_name) }, 0) catch null;
    }

    /// Hands `paths` to a file manager already running in the session, so
    /// a folder still has one window. False when none runs.
    pub fn handOff(env: *const std.process.Environ.Map, paths: []const []const u8) bool {
        var pb: [256]u8 = undefined;
        const sp = socketPath(env, &pb) orelse return false;
        const fd = c.socket(c.AF_UNIX, c.SOCK_STREAM | c.SOCK_CLOEXEC, 0);
        if (fd < 0) return false;
        defer _ = c.close(fd);
        var addr = std.mem.zeroes(c.struct_sockaddr_un);
        addr.sun_family = c.AF_UNIX;
        if (sp.len >= addr.sun_path.len) return false;
        @memcpy(addr.sun_path[0..sp.len], sp);
        if (c.connect(fd, .{ .__sockaddr_un__ = &addr }, @sizeOf(c.struct_sockaddr_un)) != 0) return false;
        for (paths) |p| {
            _ = c.write(fd, p.ptr, p.len);
            _ = c.write(fd, "\n", 1);
        }
        // An empty request opens Home.
        if (paths.len == 0) _ = c.write(fd, "\n", 1);
        return true;
    }

    /// Listens for other launches' paths.
    pub fn listen(app: *App) void {
        var pb: [256]u8 = undefined;
        const sp = socketPath(app.env, &pb) orelse return;
        _ = c.unlink(sp.ptr);
        const fd = c.socket(c.AF_UNIX, c.SOCK_STREAM | c.SOCK_CLOEXEC | c.SOCK_NONBLOCK, 0);
        if (fd < 0) return;
        var addr = std.mem.zeroes(c.struct_sockaddr_un);
        addr.sun_family = c.AF_UNIX;
        if (sp.len >= addr.sun_path.len) return;
        @memcpy(addr.sun_path[0..sp.len], sp);
        if (c.bind(fd, .{ .__sockaddr_un__ = &addr }, @sizeOf(c.struct_sockaddr_un)) != 0 or c.listen(fd, 8) != 0) {
            _ = c.close(fd);
            return;
        }
        app.listen_fd = fd;
        app.disp.watch(fd, app, onConnect);
    }

    pub fn stopListening(app: *App) void {
        if (app.listen_fd < 0) return;
        var pb: [256]u8 = undefined;
        if (socketPath(app.env, &pb)) |sp| _ = c.unlink(sp.ptr);
        _ = c.close(app.listen_fd);
        app.listen_fd = -1;
    }

    fn onConnect(ctx: *anyopaque, fd: i32) void {
        const app: *App = @ptrCast(@alignCast(ctx));
        const conn = c.accept4(fd, .{ .__sockaddr__ = null }, null, c.SOCK_CLOEXEC);
        if (conn < 0) return;
        defer _ = c.close(conn);
        // The sender writes a few lines and closes: read them all.
        var data: std.ArrayList(u8) = .empty;
        defer data.deinit(gpa);
        var buf: [4096]u8 = undefined;
        var p = [1]c.struct_pollfd{.{ .fd = conn, .events = c.POLLIN, .revents = 0 }};
        while (c.poll(&p, 1, 500) > 0) {
            const n = c.read(conn, &buf, buf.len);
            if (n <= 0) break;
            data.appendSlice(gpa, buf[0..@intCast(n)]) catch break;
        }
        var any = false;
        var lines = std.mem.tokenizeScalar(u8, data.items, '\n');
        while (lines.next()) |line| {
            any = true;
            app.openArg(line);
        }
        if (!any) _ = app.openFolder(app.home);
    }

    // ---- panels ----

    pub fn alert(app: *App, title: []const u8, message: []const u8) void {
        panels.alert(app, title, message, &.{"OK"}, null);
    }
};

/// `path` made absolute and resolved, else as it is.
pub fn realPath(path: []const u8, buf: *[std.fs.max_path_bytes]u8) []const u8 {
    var zb: [std.fs.max_path_bytes]u8 = undefined;
    const z = std.fmt.bufPrintSentinel(&zb, "{s}", .{path}, 0) catch return path;
    const r = c.realpath(z.ptr, buf) orelse return path;
    return std.mem.span(@as([*:0]const u8, @ptrCast(r)));
}
