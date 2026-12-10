//! A folder's contents: its entries with what `lstat` and `stat` say of
//! them, their types, and an inotify watch that tells when they change.
//! Entries are sorted for the list view and keep their place in the icon
//! views, which `state.zig` remembers between sessions.

const std = @import("std");
const c = @import("c");
const mime_mod = @import("mime.zig");

const gpa = std.heap.c_allocator;

pub const Kind = enum { file, dir, link_file, link_dir, broken_link, special };

pub const Entry = struct {
    /// Owned.
    name: [:0]u8,
    kind: Kind,
    size: u64,
    mtime: i64,
    ctime: i64,
    atime: i64,
    mode: u32,
    uid: u32,
    gid: u32,
    dev: u64,
    ino: u64,
    /// The type, interned in the database; null until typed.
    mime: ?[]const u8 = null,
    /// Place in the icon view, in content pixels; null until placed.
    pos: ?[2]i32 = null,
    selected: bool = false,
    hidden: bool,
    /// A cut entry shows dimmed until pasted.
    cut: bool = false,

    pub fn isDir(e: *const Entry) bool {
        return e.kind == .dir or e.kind == .link_dir;
    }

    pub fn isLink(e: *const Entry) bool {
        return e.kind == .link_file or e.kind == .link_dir or e.kind == .broken_link;
    }

    pub fn executable(e: *const Entry) bool {
        return !e.isDir() and e.mode & 0o111 != 0;
    }

    fn deinit(e: *Entry) void {
        gpa.free(e.name);
    }
};

pub const SortKey = enum { name, size, modified, kind };

pub const Folder = struct {
    /// Owned, absolute, without a trailing slash (except "/").
    path: [:0]u8,
    entries: std.ArrayList(Entry) = .empty,
    /// inotify descriptor and watch, or -1.
    fd: i32 = -1,
    wd: i32 = -1,
    /// Why the folder could not be read, if it could not.
    err: ?[]const u8 = null,
    show_hidden: bool = false,

    pub fn open(path: []const u8) !*Folder {
        const f = try gpa.create(Folder);
        f.* = .{ .path = try gpa.dupeSentinel(u8, path, 0) };
        f.fd = c.inotify_init1(c.IN_NONBLOCK | c.IN_CLOEXEC);
        if (f.fd >= 0) f.wd = c.inotify_add_watch(f.fd, f.path.ptr, c.IN_CREATE | c.IN_DELETE | c.IN_MOVED_FROM | c.IN_MOVED_TO | c.IN_ATTRIB | c.IN_CLOSE_WRITE | c.IN_DELETE_SELF | c.IN_MOVE_SELF | c.IN_MODIFY);
        f.reload();
        return f;
    }

    pub fn close(f: *Folder) void {
        for (f.entries.items) |*e| e.deinit();
        f.entries.deinit(gpa);
        if (f.fd >= 0) _ = c.close(f.fd);
        gpa.free(f.path);
        gpa.destroy(f);
    }

    /// Whether the folder itself still exists.
    pub fn exists(f: *const Folder) bool {
        var st: c.struct_stat = undefined;
        return c.stat(f.path.ptr, &st) == 0 and (st.st_mode & c.S_IFMT) == c.S_IFDIR;
    }

    /// Drains the inotify queue: true when anything changed.
    pub fn changed(f: *Folder) bool {
        if (f.fd < 0) return false;
        var any = false;
        var buf: [4096]u8 align(@alignOf(c.struct_inotify_event)) = undefined;
        while (true) {
            const n = c.read(f.fd, &buf, buf.len);
            if (n <= 0) break;
            any = true;
        }
        return any;
    }

    /// Reads the folder again, keeping the selection, places and types of
    /// entries that are still there.
    pub fn reload(f: *Folder) void {
        var old = f.entries;
        f.entries = .empty;
        defer {
            for (old.items) |*e| e.deinit();
            old.deinit(gpa);
        }
        var prev: std.StringHashMapUnmanaged(*Entry) = .empty;
        defer prev.deinit(gpa);
        for (old.items) |*e| prev.put(gpa, e.name, e) catch {};
        f.err = null;
        const dh = c.opendir(f.path.ptr) orelse {
            f.err = std.mem.span(c.strerror(std.c._errno().*));
            return;
        };
        defer _ = c.closedir(dh);
        const dfd = c.dirfd(dh);
        while (c.readdir(dh)) |de| {
            const name = std.mem.span(@as([*:0]const u8, @ptrCast(&de.*.d_name)));
            if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
            var e = statEntry(dfd, name) orelse continue;
            if (prev.get(name)) |p| {
                // The same file keeps its type unless it was replaced.
                if (p.ino == e.ino and p.mtime == e.mtime) e.mime = p.mime;
                e.pos = p.pos;
                e.selected = p.selected;
                e.cut = p.cut;
            }
            f.entries.append(gpa, e) catch e.deinit();
        }
    }

    /// The entry called `name`.
    pub fn find(f: *Folder, name: []const u8) ?*Entry {
        for (f.entries.items) |*e| if (std.mem.eql(u8, e.name, name)) return e;
        return null;
    }

    /// The entries shown: all, or those not hidden.
    pub fn shown(f: *const Folder, e: *const Entry) bool {
        return f.show_hidden or !e.hidden;
    }

    /// The full path of `name` in this folder, in `buf`.
    pub fn pathOf(f: *const Folder, name: []const u8, buf: []u8) [:0]const u8 {
        const sep: []const u8 = if (std.mem.eql(u8, f.path, "/")) "" else "/";
        return std.fmt.bufPrintSentinel(buf, "{s}{s}{s}", .{ f.path, sep, name }, 0) catch "";
    }

    /// Types every entry not yet typed: directories and links by their
    /// kind, files by name, then by contents.
    pub fn typeAll(f: *Folder, db: *mime_mod.Db) void {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        for (f.entries.items) |*e| {
            if (e.mime != null) continue;
            e.mime = switch (e.kind) {
                .dir, .link_dir => mime_mod.directory,
                .broken_link => mime_mod.symlink,
                .special => specialType(e.mode),
                .file, .link_file => db.byName(e.name) orelse blk: {
                    if (e.size == 0) break :blk mime_mod.plain;
                    break :blk db.byContent(f.pathOf(e.name, &buf)) orelse mime_mod.unknown;
                },
            };
        }
    }

    pub fn selectedCount(f: *const Folder) usize {
        var n: usize = 0;
        for (f.entries.items) |e| if (e.selected and f.shown(&e)) {
            n += 1;
        };
        return n;
    }

    pub fn selectNone(f: *Folder) void {
        for (f.entries.items) |*e| e.selected = false;
    }
};

fn specialType(mode: u32) []const u8 {
    return switch (mode & c.S_IFMT) {
        c.S_IFCHR => "inode/chardevice",
        c.S_IFBLK => "inode/blockdevice",
        c.S_IFIFO => "inode/fifo",
        c.S_IFSOCK => "inode/socket",
        else => mime_mod.unknown,
    };
}

/// An entry for `name` in the directory `dfd`, or null when it vanished.
pub fn statEntry(dfd: c_int, name: []const u8) ?Entry {
    var nbuf: [256:0]u8 = undefined;
    if (name.len >= nbuf.len) return null;
    @memcpy(nbuf[0..name.len], name);
    nbuf[name.len] = 0;
    var lst: c.struct_stat = undefined;
    if (c.fstatat(dfd, &nbuf, &lst, c.AT_SYMLINK_NOFOLLOW) != 0) return null;
    var st = lst;
    var kind: Kind = switch (lst.st_mode & c.S_IFMT) {
        c.S_IFDIR => .dir,
        c.S_IFREG => .file,
        c.S_IFLNK => .link_file,
        else => .special,
    };
    if (kind == .link_file) {
        if (c.fstatat(dfd, &nbuf, &st, 0) != 0) {
            kind = .broken_link;
            st = lst;
        } else if ((st.st_mode & c.S_IFMT) == c.S_IFDIR) kind = .link_dir;
    }
    return .{
        .name = gpa.dupeSentinel(u8, name, 0) catch return null,
        .kind = kind,
        .size = @intCast(st.st_size),
        .mtime = st.st_mtim.tv_sec,
        .ctime = st.st_ctim.tv_sec,
        .atime = st.st_atim.tv_sec,
        .mode = st.st_mode,
        .uid = st.st_uid,
        .gid = st.st_gid,
        .dev = st.st_dev,
        .ino = st.st_ino,
        .hidden = name.len > 0 and (name[0] == '.' or name[name.len - 1] == '~'),
    };
}

/// Compares names as people read them: case-insensitive, with runs of
/// digits compared by value, so "file9" comes before "file10".
pub fn naturalLess(a: []const u8, b: []const u8) bool {
    return naturalOrder(a, b) == .lt;
}

pub fn naturalOrder(a: []const u8, b: []const u8) std.math.Order {
    var i: usize = 0;
    var j: usize = 0;
    while (i < a.len and j < b.len) {
        if (std.ascii.isDigit(a[i]) and std.ascii.isDigit(b[j])) {
            // Skip leading zeros, then the longer run is bigger.
            var ie = i;
            while (ie < a.len and std.ascii.isDigit(a[ie])) ie += 1;
            var je = j;
            while (je < b.len and std.ascii.isDigit(b[je])) je += 1;
            var ia = i;
            while (ia + 1 < ie and a[ia] == '0') ia += 1;
            var jb = j;
            while (jb + 1 < je and b[jb] == '0') jb += 1;
            if (ie - ia != je - jb) return std.math.order(ie - ia, je - jb);
            const o = std.mem.order(u8, a[ia..ie], b[jb..je]);
            if (o != .eq) return o;
            i = ie;
            j = je;
            continue;
        }
        const x = std.ascii.toLower(a[i]);
        const y = std.ascii.toLower(b[j]);
        if (x != y) return std.math.order(x, y);
        i += 1;
        j += 1;
    }
    if (a.len - i != b.len - j) return std.math.order(a.len - i, b.len - j);
    return std.mem.order(u8, a, b);
}

pub const Sort = struct {
    key: SortKey = .name,
    descending: bool = false,
    folders_first: bool = true,

    pub fn less(s: Sort, a: *const Entry, b: *const Entry) bool {
        if (s.folders_first and a.isDir() != b.isDir()) return a.isDir();
        const o: std.math.Order = switch (s.key) {
            .name => naturalOrder(a.name, b.name),
            .size => std.math.order(a.size, b.size),
            .modified => std.math.order(a.mtime, b.mtime),
            .kind => std.mem.order(u8, a.mime orelse "", b.mime orelse ""),
        };
        const r = if (o == .eq) naturalOrder(a.name, b.name) else o;
        return if (s.descending) r == .gt else r == .lt;
    }
};

/// Sizes as Tracker shows them: bytes, then K, M, G and T with one
/// decimal below 10 (powers of 1024).
pub fn formatSize(buf: []u8, n: u64) []const u8 {
    if (n < 1024) return std.fmt.bufPrint(buf, "{d} bytes", .{n}) catch "";
    const units = [_][]const u8{ "KiB", "MiB", "GiB", "TiB", "PiB" };
    var v: f64 = @floatFromInt(n);
    var u: usize = 0;
    v /= 1024;
    while (v >= 1024 and u + 1 < units.len) : (u += 1) v /= 1024;
    if (v < 10) return std.fmt.bufPrint(buf, "{d:.1} {s}", .{ v, units[u] }) catch "";
    return std.fmt.bufPrint(buf, "{d:.0} {s}", .{ v, units[u] }) catch "";
}

/// A date as "Dec 10 2026, 17:20", in local time.
pub fn formatDate(buf: []u8, t: i64) []const u8 {
    var tt: c.time_t = @intCast(t);
    var tm: c.struct_tm = undefined;
    if (c.localtime_r(&tt, &tm) == null) return "";
    const n = c.strftime(buf.ptr, buf.len, "%b %e %Y, %H:%M", &tm);
    return buf[0..n];
}

/// "rwxr-xr-x" for a mode.
pub fn formatMode(buf: *[10]u8, mode: u32) []const u8 {
    buf[0] = switch (mode & c.S_IFMT) {
        c.S_IFDIR => 'd',
        c.S_IFLNK => 'l',
        else => '-',
    };
    const chars = "rwxrwxrwx";
    for (0..9) |i| buf[i + 1] = if (mode & (@as(u32, 0o400) >> @intCast(i)) != 0) chars[i] else '-';
    return buf;
}

test "natural order" {
    try std.testing.expect(naturalLess("file9", "file10"));
    try std.testing.expect(naturalLess("File2", "file10"));
    try std.testing.expect(!naturalLess("b", "A"));
    try std.testing.expect(naturalLess("a007", "a8"));
    try std.testing.expect(naturalLess("abc", "abcd"));
    try std.testing.expectEqual(std.math.Order.eq, naturalOrder("x", "x"));
}

test "sizes" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("1023 bytes", formatSize(&buf, 1023));
    try std.testing.expectEqualStrings("1.0 KiB", formatSize(&buf, 1024));
    try std.testing.expectEqualStrings("15 MiB", formatSize(&buf, 15 * 1024 * 1024 + 1000));
}

test "reading a folder" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.txt", .data = "hello" });
    try tmp.dir.createDir(std.testing.io, "sub", .default_dir);
    try tmp.dir.symLink(std.testing.io, "sub", "link", .{});
    try tmp.dir.symLink(std.testing.io, "missing", "dangling", .{});
    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(std.testing.io, &pbuf);
    const f = try Folder.open(pbuf[0..n]);
    defer f.close();
    try std.testing.expectEqual(@as(usize, 4), f.entries.items.len);
    try std.testing.expectEqual(Kind.file, f.find("a.txt").?.kind);
    try std.testing.expectEqual(@as(u64, 5), f.find("a.txt").?.size);
    try std.testing.expectEqual(Kind.dir, f.find("sub").?.kind);
    try std.testing.expectEqual(Kind.link_dir, f.find("link").?.kind);
    try std.testing.expectEqual(Kind.broken_link, f.find("dangling").?.kind);
    // A reload keeps the selection.
    f.find("a.txt").?.selected = true;
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "b.txt", .data = "" });
    try std.testing.expect(f.changed());
    f.reload();
    try std.testing.expect(f.find("a.txt").?.selected);
    try std.testing.expect(f.find("b.txt") != null);
}
