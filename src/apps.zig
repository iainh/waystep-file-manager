//! Opening files with applications: the desktop entries that say which
//! types they open (MimeType), the user's defaults from the mimeapps.list
//! files, read as xdg-mime reads them, and starting a program detached
//! from the file manager. Desktop entries are parsed and their Exec lines
//! expanded with WayStep's own code (wm/xdgmenu.zig, tools/default.zig).

const std = @import("std");
const c = @import("c");
const toolkit = @import("toolkit");
const xdgmenu = toolkit.xdgmenu;
const default = toolkit.tools.default;
const mime_mod = @import("mime.zig");

const gpa = std.heap.c_allocator;
const log = std.log.scoped(.apps);

/// The file manager's own desktop file ID. Open With leaves it out, as
/// Open is what it does.
pub const self_id = "waystep-file-manager.desktop";

pub const App = struct {
    /// The desktop file ID, such as "org.gnome.eog.desktop".
    id: []const u8,
    name: []const u8,
    icon: ?[]const u8,
    path: []const u8,
    entry: xdgmenu.DesktopEntry,
};

pub const Apps = struct {
    arena: std.heap.ArenaAllocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    home: []const u8,
    list: std.ArrayList(App) = .empty,
    /// Type to the indices of the applications that open it, in the
    /// order found.
    by_mime: std.StringHashMapUnmanaged(std.ArrayList(usize)) = .empty,
    /// mimeapps.list contents, most important first.
    lists: std.ArrayList([]const u8) = .empty,
    loaded: bool = false,

    pub fn init(io: std.Io, env: *const std.process.Environ.Map, home: []const u8) Apps {
        return .{ .arena = .init(gpa), .io = io, .env = env, .home = home };
    }

    pub fn deinit(a: *Apps) void {
        a.arena.deinit();
    }

    /// Reads the desktop entries and mimeapps.list files once.
    fn load(a: *Apps) void {
        if (a.loaded) return;
        a.loaded = true;
        const ar = a.arena.allocator();
        const dirs = xdgmenu.applicationDirs(ar, a.env, a.home) catch return;
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        for (dirs) |d| a.scanDir(d, "", &seen, 0);
        const files = default.mimeappsFiles(ar, a.env, a.home, dirs) catch return;
        for (files) |f| {
            const data = std.Io.Dir.cwd().readFileAlloc(a.io, f, ar, .limited(1 << 20)) catch continue;
            a.lists.append(ar, data) catch {};
        }
    }

    fn scanDir(a: *Apps, dir: []const u8, prefix: []const u8, seen: *std.StringHashMapUnmanaged(void), depth: u32) void {
        if (depth > 6) return;
        const ar = a.arena.allocator();
        const z = ar.dupeSentinel(u8, dir, 0) catch return;
        const dh = c.opendir(z.ptr) orelse return;
        defer _ = c.closedir(dh);
        const filter = xdgmenu.Filter.fromEnv(a.env);
        while (c.readdir(dh)) |de| {
            const name = std.mem.span(@as([*:0]const u8, @ptrCast(&de.*.d_name)));
            if (name.len == 0 or name[0] == '.') continue;
            const full = std.fs.path.join(ar, &.{ dir, name }) catch continue;
            if (de.*.d_type == c.DT_DIR) {
                const sub = std.mem.concat(ar, u8, &.{ prefix, name, "-" }) catch continue;
                a.scanDir(full, sub, seen, depth + 1);
                continue;
            }
            if (!std.mem.endsWith(u8, name, ".desktop")) continue;
            const id = std.mem.concat(ar, u8, &.{ prefix, name }) catch continue;
            const gop = seen.getOrPut(ar, id) catch continue;
            if (gop.found_existing) continue;
            const data = std.Io.Dir.cwd().readFileAlloc(a.io, full, ar, .limited(1 << 20)) catch continue;
            const locale = xdgmenu.Locale.fromEnv(a.env);
            const e = (xdgmenu.parse(ar, data, locale) catch continue) orelse continue;
            // Hidden entries still open files (NoDisplay apps often exist
            // only for that); entries for other desktops do not.
            if (!std.mem.eql(u8, e.type, "Application") or e.hidden or e.exec == null or e.name == null) continue;
            var shown = e;
            shown.no_display = false;
            if (!filter.shows(shown)) continue;
            const idx = a.list.items.len;
            a.list.append(ar, .{ .id = id, .name = e.name.?, .icon = e.icon, .path = full, .entry = e }) catch continue;
            var types = std.mem.tokenizeScalar(u8, e.mime_type, ';');
            while (types.next()) |t| {
                const m = std.mem.trim(u8, t, " ");
                const g = a.by_mime.getOrPut(ar, m) catch continue;
                if (!g.found_existing) {
                    g.key_ptr.* = ar.dupe(u8, m) catch continue;
                    g.value_ptr.* = .empty;
                }
                g.value_ptr.append(ar, idx) catch {};
            }
        }
    }

    /// The application with the desktop file ID `id`.
    pub fn find(a: *Apps, id: []const u8) ?*App {
        a.load();
        return &a.list.items[a.byId(id) orelse return null];
    }

    /// Makes `id` the default application for `mime` in the user's
    /// mimeapps.list, which every desktop reads.
    pub fn setDefault(a: *Apps, mime: []const u8, id: []const u8) void {
        var pb: [std.fs.max_path_bytes]u8 = undefined;
        const cfg = if (a.env.get("XDG_CONFIG_HOME")) |x| (if (x.len > 0 and x[0] == '/') x else null) else null;
        const file = (if (cfg) |x| std.fmt.bufPrint(&pb, "{s}/mimeapps.list", .{x}) else std.fmt.bufPrint(&pb, "{s}/.config/mimeapps.list", .{a.home})) catch return;
        const old = std.Io.Dir.cwd().readFileAlloc(a.io, file, gpa, .limited(1 << 20)) catch gpa.dupe(u8, "") catch return;
        defer gpa.free(old);
        const new = withDefault(gpa, old, mime, id) catch return;
        defer gpa.free(new);
        const dir = std.fs.path.dirname(file) orelse return;
        var db: [std.fs.max_path_bytes]u8 = undefined;
        @import("state.zig").makePath(std.fmt.bufPrintSentinel(&db, "{s}", .{dir}, 0) catch return);
        std.Io.Dir.cwd().writeFile(a.io, .{ .sub_path = file, .data = new }) catch |e| log.info("cannot write {s}: {t}", .{ file, e });
        // Read the lists again when next asked.
        a.arena.deinit();
        a.* = .init(a.io, a.env, a.home);
    }

    fn byId(a: *Apps, id: []const u8) ?usize {
        for (a.list.items, 0..) |app, i| if (std.mem.eql(u8, app.id, id)) return i;
        return null;
    }

    fn removed(a: *Apps, mime: []const u8, id: []const u8) bool {
        for (a.lists.items) |data| if (groupValue(data, "Removed Associations", mime)) |v| {
            var it = std.mem.tokenizeScalar(u8, v, ';');
            while (it.next()) |x| if (std.mem.eql(u8, std.mem.trim(u8, x, " "), id)) return true;
        };
        return false;
    }

    /// The default application for `mime`, trying its parent types too.
    pub fn defaultFor(a: *Apps, db: *const mime_mod.Db, mime: []const u8) ?*App {
        a.load();
        var buf: [16][]const u8 = undefined;
        for (lineage(db, mime, &buf)) |m| {
            for (a.lists.items) |data| {
                var ids = std.mem.tokenizeScalar(u8, default.defaultsFor(data, m) orelse continue, ';');
                while (ids.next()) |id| if (a.byId(std.mem.trim(u8, id, " "))) |i| return &a.list.items[i];
            }
            for (a.lists.items) |data| if (groupValue(data, "Added Associations", m)) |v| {
                var ids = std.mem.tokenizeScalar(u8, v, ';');
                while (ids.next()) |id| if (a.byId(std.mem.trim(u8, id, " "))) |i| return &a.list.items[i];
            };
            if (a.by_mime.get(m)) |l| for (l.items) |i| {
                if (!a.removed(m, a.list.items[i].id)) return &a.list.items[i];
            };
        }
        return null;
    }

    /// Every application that opens `mime` or a parent of it, the
    /// default first, each once. The caller frees the slice.
    pub fn forMime(a: *Apps, db: *const mime_mod.Db, mime: []const u8) []*App {
        a.load();
        var out: std.ArrayList(*App) = .empty;
        if (a.defaultFor(db, mime)) |d| out.append(gpa, d) catch {};
        var buf: [16][]const u8 = undefined;
        for (lineage(db, mime, &buf)) |m| {
            // Generic types match almost every program; leave them out
            // unless nothing else matched.
            if (std.mem.eql(u8, m, mime_mod.unknown) and out.items.len > 0) continue;
            if (a.by_mime.get(m)) |l| for (l.items) |i| {
                const app = &a.list.items[i];
                if (a.removed(m, app.id)) continue;
                for (out.items) |x| {
                    if (x == app) break;
                } else out.append(gpa, app) catch {};
            };
        }
        return out.toOwnedSlice(gpa) catch &.{};
    }

    /// Every application, sorted by name, for "Open With > Other". The
    /// caller frees the slice.
    pub fn all(a: *Apps) []*App {
        a.load();
        var out: std.ArrayList(*App) = .empty;
        for (a.list.items) |*app| if (!app.entry.no_display) out.append(gpa, app) catch {};
        std.mem.sort(*App, out.items, {}, struct {
            fn f(_: void, x: *App, y: *App) bool {
                return std.ascii.lessThanIgnoreCase(x.name, y.name);
            }
        }.f);
        return out.toOwnedSlice(gpa) catch &.{};
    }

    /// Opens `paths` with `app`: one process per file unless its Exec
    /// takes a list (%F, %U), run in `cwd`.
    pub fn launch(a: *Apps, app: *const App, paths: []const []const u8, cwd: ?[]const u8) void {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const ar = arena.allocator();
        const exec = app.entry.exec orelse return;
        const takes_list = std.mem.indexOf(u8, exec, "%F") != null or std.mem.indexOf(u8, exec, "%U") != null;
        if (paths.len == 0) {
            const sh = (xdgmenu.shellCommand(ar, app.entry, app.path, null) catch return) orelse return;
            return spawnShell(sh, cwd);
        }
        if (takes_list and paths.len > 1) {
            // Expand with a placeholder, then put the quoted list there.
            const mark = "WAYSTEP_FM_FILES_7f3a";
            const sh = (xdgmenu.shellCommand(ar, app.entry, app.path, mark) catch return) orelse return;
            var files: std.ArrayList(u8) = .empty;
            for (paths, 0..) |p, i| {
                if (i > 0) files.append(ar, ' ') catch return;
                xdgmenu.appendShellWord(ar, &files, p) catch return;
            }
            const full = std.mem.replaceOwned(u8, ar, sh, mark, files.items) catch return;
            return spawnShell(full, cwd);
        }
        for (paths) |p| {
            const sh = (xdgmenu.shellCommand(ar, app.entry, app.path, p) catch continue) orelse continue;
            spawnShell(sh, cwd);
        }
        _ = a;
    }
};

/// `mime`, then its ancestors breadth first.
fn lineage(db: *const mime_mod.Db, mime: []const u8, buf: *[16][]const u8) [][]const u8 {
    buf[0] = db.unalias(mime);
    var n: usize = 1;
    var i: usize = 0;
    while (i < n) : (i += 1) {
        var pb: [8][]const u8 = undefined;
        for (db.parentsOf(buf[i], &pb)) |p| {
            for (buf[0..n]) |x| {
                if (std.mem.eql(u8, x, p)) break;
            } else if (n < buf.len) {
                buf[n] = p;
                n += 1;
            }
        }
    }
    return buf[0..n];
}

/// mimeapps.list `data` with `id` as the default for `mime`: the key of
/// [Default Applications] replaced, or added to the group, which is added
/// when missing. Everything else is kept as it is.
pub fn withDefault(alloc: std.mem.Allocator, data: []const u8, mime: []const u8, id: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    const group = "Default Applications";
    var in_group = false;
    var done = false;
    var lines = std.mem.splitScalar(u8, data, '\n');
    var first = true;
    while (lines.next()) |raw| {
        if (!first) try out.append(alloc, '\n');
        first = false;
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len > 0 and line[0] == '[') {
            if (in_group and !done) {
                try out.print(alloc, "{s}={s};\n", .{ mime, id });
                done = true;
            }
            in_group = std.mem.eql(u8, line, "[" ++ group ++ "]");
        } else if (in_group and !done) if (std.mem.indexOfScalar(u8, line, '=')) |eq| {
            if (std.mem.eql(u8, std.mem.trimEnd(u8, line[0..eq], " "), mime)) {
                try out.print(alloc, "{s}={s};", .{ mime, id });
                done = true;
                continue;
            }
        };
        try out.appendSlice(alloc, raw);
    }
    if (!done) {
        if (in_group) {
            if (out.items.len > 0 and out.items[out.items.len - 1] != '\n') try out.append(alloc, '\n');
        } else {
            if (out.items.len > 0 and out.items[out.items.len - 1] != '\n') try out.append(alloc, '\n');
            if (out.items.len > 0) try out.append(alloc, '\n');
            try out.appendSlice(alloc, "[" ++ group ++ "]\n");
        }
        try out.print(alloc, "{s}={s};\n", .{ mime, id });
    }
    return out.toOwnedSlice(alloc);
}

/// A key of `group` in an ini-style file.
pub fn groupValue(data: []const u8, group: []const u8, key: []const u8) ?[]const u8 {
    var in_group = false;
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        if (line[0] == '[') {
            in_group = line.len == group.len + 2 and std.mem.eql(u8, line[1 .. line.len - 1], group);
            continue;
        }
        if (!in_group) continue;
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        if (std.mem.eql(u8, std.mem.trimEnd(u8, line[0..eq], " "), key)) return std.mem.trim(u8, line[eq + 1 ..], " ");
    }
    return null;
}

/// Runs `sh -c command` in `cwd`, detached: a grandchild in its own
/// session, so it outlives the file manager and leaves no zombie.
pub fn spawnShell(command: []const u8, cwd: ?[]const u8) void {
    const cmd = gpa.dupeSentinel(u8, command, 0) catch return;
    defer gpa.free(cmd);
    const dir: ?[:0]u8 = if (cwd) |d| gpa.dupeSentinel(u8, d, 0) catch null else null;
    defer if (dir) |d| gpa.free(d);
    log.info("running {s}", .{command});
    const pid = c.fork();
    if (pid < 0) return;
    if (pid == 0) {
        if (c.fork() != 0) c._exit(0);
        _ = c.setsid();
        if (dir) |d| _ = c.chdir(d.ptr);
        // Programs must not inherit the file manager's descriptors.
        const devnull = c.open("/dev/null", c.O_RDWR);
        if (devnull >= 0) _ = c.dup2(devnull, 0);
        var fd: c_int = 3;
        while (fd < 1024) : (fd += 1) _ = c.close(fd);
        _ = c.signal(c.SIGPIPE, c.SIG_DFL);
        const argv = [_:null]?[*:0]const u8{ "/bin/sh", "-c", cmd.ptr, null };
        _ = c.execv("/bin/sh", @ptrCast(&argv));
        c._exit(127);
    }
    var status: c_int = 0;
    _ = c.waitpid(pid, &status, 0);
}

/// Runs `argv` detached, as spawnShell does.
pub fn spawn(argv: []const []const u8, cwd: ?[]const u8) void {
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(gpa);
    line.appendSlice(gpa, "exec") catch return;
    for (argv) |w| {
        line.append(gpa, ' ') catch return;
        xdgmenu.appendShellWord(gpa, &line, w) catch return;
    }
    spawnShell(line.items, cwd);
}

test "mimeapps groups" {
    const data =
        \\[Default Applications]
        \\image/png=a.desktop;
        \\[Added Associations]
        \\image/png=b.desktop;c.desktop
        \\[Removed Associations]
        \\image/png = d.desktop
    ;
    try std.testing.expectEqualStrings("b.desktop;c.desktop", groupValue(data, "Added Associations", "image/png").?);
    try std.testing.expectEqualStrings("d.desktop", groupValue(data, "Removed Associations", "image/png").?);
    try std.testing.expect(groupValue(data, "Added Associations", "image/jpeg") == null);
}

test "set a default application" {
    const t = std.testing;
    const a = t.allocator;
    const data =
        \\[Added Associations]
        \\image/png=b.desktop;
        \\
        \\[Default Applications]
        \\image/png=a.desktop;
        \\text/plain=ed.desktop;
        \\
    ;
    const replaced = try withDefault(a, data, "image/png", "c.desktop");
    defer a.free(replaced);
    try t.expectEqualStrings("c.desktop;", groupValue(replaced, "Default Applications", "image/png").?);
    // Other groups' keys of the same type are left alone.
    try t.expectEqualStrings("b.desktop;", groupValue(replaced, "Added Associations", "image/png").?);
    try t.expectEqualStrings("ed.desktop;", groupValue(replaced, "Default Applications", "text/plain").?);

    const added = try withDefault(a, data, "image/gif", "g.desktop");
    defer a.free(added);
    try t.expectEqualStrings("g.desktop;", groupValue(added, "Default Applications", "image/gif").?);
    try t.expectEqualStrings("a.desktop;", groupValue(added, "Default Applications", "image/png").?);

    const fresh = try withDefault(a, "[Added Associations]\nx/y=z.desktop;", "image/gif", "g.desktop");
    defer a.free(fresh);
    try t.expectEqualStrings("g.desktop;", groupValue(fresh, "Default Applications", "image/gif").?);
    try t.expect(groupValue(fresh, "Added Associations", "image/gif") == null);

    const empty = try withDefault(a, "", "image/gif", "g.desktop");
    defer a.free(empty);
    try t.expectEqualStrings("[Default Applications]\nimage/gif=g.desktop;\n", empty);
}
