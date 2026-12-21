//! What each folder's window remembers, as Tracker keeps it in a folder's
//! attributes: its size, view, sort order, whether hidden files show, and
//! where each icon sits in the two icon views. Linux file systems cannot
//! all hold extended attributes, so it is kept in a small text file per
//! folder under $XDG_STATE_HOME/waystep/FileManager, named by a hash of
//! the folder's path:
//!
//!     path /home/me/Pictures
//!     size 560 420
//!     view icons
//!     sort name ascending
//!     hidden no
//!     aligned yes
//!     columns 300 0 0 0
//!     icon 24 16 holiday.jpg
//!     mini 8 4 holiday.jpg
//!
//! Names come last on their line, with "\n" and "\\" escaped.

const std = @import("std");
const c = @import("c");
const ops = @import("ops.zig");

const gpa = std.heap.c_allocator;

pub const View = enum { icons, mini, list };
pub const SortKey = @import("folder.zig").SortKey;

pub const Place = struct { x: i32, y: i32 };

pub const State = struct {
    width: i32 = 0,
    height: i32 = 0,
    view: View = .icons,
    sort: SortKey = .name,
    descending: bool = false,
    hidden: bool = false,
    /// Icons moved by hand snap to the grid.
    aligned: bool = true,
    /// The list's column widths, in the order of `SortKey`, as set by
    /// hand; 0 for the default.
    columns: [4]i32 = .{ 0, 0, 0, 0 },
    /// Names (owned) to places, one map per icon view.
    icons: std.StringHashMapUnmanaged(Place) = .empty,
    mini: std.StringHashMapUnmanaged(Place) = .empty,

    pub fn deinit(s: *State) void {
        inline for (.{ &s.icons, &s.mini }) |m| {
            var it = m.keyIterator();
            while (it.next()) |k| gpa.free(k.*);
            m.deinit(gpa);
        }
    }

    pub fn places(s: *State, view: View) *std.StringHashMapUnmanaged(Place) {
        return if (view == .mini) &s.mini else &s.icons;
    }

    pub fn setPlace(s: *State, view: View, name: []const u8, p: Place) void {
        const m = s.places(view);
        if (m.getPtr(name)) |v| {
            v.* = p;
            return;
        }
        const k = gpa.dupe(u8, name) catch return;
        m.put(gpa, k, p) catch gpa.free(k);
    }

    pub fn clearPlaces(s: *State, view: View) void {
        const m = s.places(view);
        var it = m.keyIterator();
        while (it.next()) |k| gpa.free(k.*);
        m.clearRetainingCapacity();
    }

    /// Forgets the places of names not in `keep`.
    pub fn prune(s: *State, keep: *const std.StringHashMapUnmanaged(void)) void {
        inline for (.{ &s.icons, &s.mini }) |m| {
            var dead: std.ArrayList([]const u8) = .empty;
            defer dead.deinit(gpa);
            var it = m.keyIterator();
            while (it.next()) |k| if (!keep.contains(k.*)) dead.append(gpa, k.*) catch {};
            for (dead.items) |k| {
                _ = m.remove(k);
                gpa.free(k);
            }
        }
    }

    pub fn parse(data: []const u8) State {
        var s: State = .{};
        var lines = std.mem.splitScalar(u8, data, '\n');
        while (lines.next()) |line| {
            var it = std.mem.tokenizeScalar(u8, line, ' ');
            const key = it.next() orelse continue;
            if (std.mem.eql(u8, key, "size")) {
                s.width = std.fmt.parseInt(i32, it.next() orelse continue, 10) catch 0;
                s.height = std.fmt.parseInt(i32, it.next() orelse continue, 10) catch 0;
            } else if (std.mem.eql(u8, key, "view")) {
                s.view = std.meta.stringToEnum(View, it.next() orelse continue) orelse .icons;
            } else if (std.mem.eql(u8, key, "sort")) {
                s.sort = std.meta.stringToEnum(SortKey, it.next() orelse continue) orelse .name;
                s.descending = std.mem.eql(u8, it.next() orelse "", "descending");
            } else if (std.mem.eql(u8, key, "hidden")) {
                s.hidden = std.mem.eql(u8, it.next() orelse "", "yes");
            } else if (std.mem.eql(u8, key, "aligned")) {
                s.aligned = !std.mem.eql(u8, it.next() orelse "", "no");
            } else if (std.mem.eql(u8, key, "columns")) {
                for (&s.columns) |*cw| cw.* = @max(0, std.fmt.parseInt(i32, it.next() orelse break, 10) catch 0);
            } else if (std.mem.eql(u8, key, "icon") or std.mem.eql(u8, key, "mini")) {
                const x = std.fmt.parseInt(i32, it.next() orelse continue, 10) catch continue;
                const y = std.fmt.parseInt(i32, it.next() orelse continue, 10) catch continue;
                // The name is the rest of the line after the third space.
                var spaces: usize = 0;
                var start: usize = line.len;
                for (line, 0..) |ch, i| if (ch == ' ') {
                    spaces += 1;
                    if (spaces == 3) {
                        start = i + 1;
                        break;
                    }
                };
                if (start >= line.len) continue;
                var nbuf: [1024]u8 = undefined;
                const name = unescape(line[start..], &nbuf) orelse continue;
                s.setPlace(if (key[0] == 'm') .mini else .icons, name, .{ .x = x, .y = y });
            }
        }
        return s;
    }

    pub fn write(s: *const State, w: *std.Io.Writer, path: []const u8) !void {
        try w.print("path ", .{});
        try writeEscaped(w, path);
        try w.print("\nsize {d} {d}\nview {t}\nsort {t} {s}\nhidden {s}\naligned {s}\n", .{
            s.width,                                         s.height,                      s.view,                         s.sort,
            if (s.descending) "descending" else "ascending", if (s.hidden) "yes" else "no", if (s.aligned) "yes" else "no",
        });
        try w.print("columns {d} {d} {d} {d}\n", .{ s.columns[0], s.columns[1], s.columns[2], s.columns[3] });
        inline for (.{ .{ "icon", &s.icons }, .{ "mini", &s.mini } }) |e| {
            var it = e[1].iterator();
            while (it.next()) |kv| {
                try w.print("{s} {d} {d} ", .{ e[0], kv.value_ptr.x, kv.value_ptr.y });
                try writeEscaped(w, kv.key_ptr.*);
                try w.writeByte('\n');
            }
        }
    }
};

fn writeEscaped(w: *std.Io.Writer, s: []const u8) !void {
    for (s) |ch| switch (ch) {
        '\n' => try w.writeAll("\\n"),
        '\\' => try w.writeAll("\\\\"),
        else => try w.writeByte(ch),
    };
}

fn unescape(s: []const u8, buf: []u8) ?[]const u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (n >= buf.len) return null;
        if (s[i] == '\\' and i + 1 < s.len) {
            i += 1;
            buf[n] = if (s[i] == 'n') '\n' else s[i];
        } else buf[n] = s[i];
        n += 1;
    }
    return buf[0..n];
}

/// Where the folders' states live.
pub const Store = struct {
    dir: [:0]u8,
    io: std.Io,

    pub fn init(io: std.Io, env: *const std.process.Environ.Map, home: []const u8) Store {
        const base = if (env.get("XDG_STATE_HOME")) |x| (if (x.len > 0 and x[0] == '/') x else null) else null;
        const dir = if (base) |b|
            std.fmt.allocPrintSentinel(gpa, "{s}/waystep/FileManager", .{b}, 0) catch unreachable
        else
            std.fmt.allocPrintSentinel(gpa, "{s}/.local/state/waystep/FileManager", .{home}, 0) catch unreachable;
        makePath(dir);
        return .{ .dir = dir, .io = io };
    }

    fn fileFor(st: *const Store, path: []const u8, buf: []u8) [:0]const u8 {
        const h = std.hash.Wyhash.hash(0x57a7, path);
        return std.fmt.bufPrintSentinel(buf, "{s}/{x:0>16}", .{ st.dir, h }, 0) catch "";
    }

    /// The state of the folder at `path`, or the defaults.
    pub fn load(st: *const Store, path: []const u8) State {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const file = st.fileFor(path, &buf);
        const data = std.Io.Dir.cwd().readFileAlloc(st.io, file, gpa, .limited(4 << 20)) catch return .{};
        defer gpa.free(data);
        // A hash collision leaves another folder's state: ignore it.
        const first = std.mem.sliceTo(data, '\n');
        var pbuf: [std.fs.max_path_bytes]u8 = undefined;
        if (!std.mem.startsWith(u8, first, "path ")) return .{};
        const saved = unescape(first[5..], &pbuf) orelse return .{};
        if (!std.mem.eql(u8, saved, path)) return .{};
        return State.parse(data);
    }

    /// Saves it, through a temporary file renamed into place.
    pub fn save(st: *const Store, path: []const u8, s: *const State) void {
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        s.write(&out.writer, path) catch return;
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const file = st.fileFor(path, &buf);
        var tbuf: [std.fs.max_path_bytes]u8 = undefined;
        const tmp = std.fmt.bufPrintSentinel(&tbuf, "{s}.tmp", .{file}, 0) catch return;
        const fd = c.open(tmp.ptr, c.O_WRONLY | c.O_CREAT | c.O_TRUNC | c.O_CLOEXEC, @as(c_uint, 0o600));
        if (fd < 0) return;
        const data = out.written();
        var off: usize = 0;
        while (off < data.len) {
            const n = c.write(fd, data.ptr + off, data.len - off);
            if (n <= 0) break;
            off += @intCast(n);
        }
        _ = c.close(fd);
        if (off == data.len) _ = c.rename(tmp.ptr, file.ptr) else _ = c.unlink(tmp.ptr);
    }

    /// The folder at `old` was renamed or moved to `new`: its state, and
    /// that of each folder inside it, goes with it, as Tracker's does in
    /// the folders' attributes.
    pub fn moveTree(st: *const Store, old: []const u8, new: []const u8) void {
        if (std.mem.eql(u8, old, new)) return;
        const dh = c.opendir(st.dir.ptr) orelse return;
        defer _ = c.closedir(dh);
        // Collected first: saving adds files to the folder being read.
        var found: std.ArrayList([]u8) = .empty;
        defer {
            for (found.items) |p| gpa.free(p);
            found.deinit(gpa);
        }
        while (c.readdir(dh)) |de| {
            const name = std.mem.span(@as([*:0]const u8, @ptrCast(&de.*.d_name)));
            if (name.len != 16) continue;
            var fb: [std.fs.max_path_bytes]u8 = undefined;
            const file = std.fmt.bufPrintSentinel(&fb, "{s}/{s}", .{ st.dir, name }, 0) catch continue;
            const fd = c.open(file.ptr, c.O_RDONLY | c.O_CLOEXEC);
            if (fd < 0) continue;
            var head: [std.fs.max_path_bytes + 16]u8 = undefined;
            const n = c.read(fd, &head, head.len);
            _ = c.close(fd);
            if (n <= 0) continue;
            const first = std.mem.sliceTo(head[0..@intCast(n)], '\n');
            if (!std.mem.startsWith(u8, first, "path ")) continue;
            var pbuf: [std.fs.max_path_bytes]u8 = undefined;
            const saved = unescape(first[5..], &pbuf) orelse continue;
            if (!ops.isWithin(saved, old)) continue;
            found.append(gpa, gpa.dupe(u8, saved) catch continue) catch {};
        }
        for (found.items) |from| {
            var to_buf: [std.fs.max_path_bytes]u8 = undefined;
            const to = std.fmt.bufPrint(&to_buf, "{s}{s}", .{ new, from[old.len..] }) catch continue;
            var s = st.load(from);
            defer s.deinit();
            st.save(to, &s);
            var fb: [std.fs.max_path_bytes]u8 = undefined;
            _ = c.unlink(st.fileFor(from, &fb).ptr);
        }
    }
};

/// mkdir -p.
pub fn makePath(path: [:0]const u8) void {
    var buf: [std.fs.max_path_bytes:0]u8 = undefined;
    if (path.len >= buf.len) return;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    var i: usize = 1;
    while (i <= path.len) : (i += 1) {
        if (i == path.len or buf[i] == '/') {
            const saved = buf[i];
            buf[i] = 0;
            _ = c.mkdir(&buf, 0o755);
            buf[i] = saved;
        }
    }
}

test "state follows a moved folder and those inside it" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var rb: [std.fs.max_path_bytes]u8 = undefined;
    const rn = try tmp.dir.realPath(io, &rb);
    const dir = try std.testing.allocator.dupeSentinel(u8, rb[0..rn], 0);
    defer std.testing.allocator.free(dir);
    const st: Store = .{ .dir = dir, .io = io };
    for ([_]struct { []const u8, i32 }{ .{ "/p/a", 300 }, .{ "/p/a/x", 410 }, .{ "/p/ab", 520 } }) |e| {
        var s: State = .{ .width = e[1] };
        s.setPlace(.icons, "kept.txt", .{ .x = 7, .y = 9 });
        defer s.deinit();
        st.save(e[0], &s);
    }
    st.moveTree("/p/a", "/q/z");
    var moved = st.load("/q/z");
    defer moved.deinit();
    try std.testing.expectEqual(@as(i32, 300), moved.width);
    try std.testing.expectEqual(Place{ .x = 7, .y = 9 }, moved.icons.get("kept.txt").?);
    var inner = st.load("/q/z/x");
    defer inner.deinit();
    try std.testing.expectEqual(@as(i32, 410), inner.width);
    var gone = st.load("/p/a");
    defer gone.deinit();
    try std.testing.expectEqual(@as(i32, 0), gone.width);
    // A folder whose name only starts the same stays.
    var other = st.load("/p/ab");
    defer other.deinit();
    try std.testing.expectEqual(@as(i32, 520), other.width);
}

test "state round trip" {
    var s: State = .{ .width = 500, .height = 300, .view = .mini, .sort = .size, .descending = true, .hidden = true, .aligned = false, .columns = .{ 240, 0, 0, 95 } };
    defer s.deinit();
    s.setPlace(.icons, "a b.txt", .{ .x = 10, .y = -4 });
    s.setPlace(.mini, "line\nbreak\\x", .{ .x = 3, .y = 7 });
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try s.write(&out.writer, "/tmp/x");
    var r = State.parse(out.written());
    defer r.deinit();
    try std.testing.expectEqual(@as(i32, 500), r.width);
    try std.testing.expectEqual(View.mini, r.view);
    try std.testing.expectEqual(SortKey.size, r.sort);
    try std.testing.expect(r.descending and r.hidden and !r.aligned);
    try std.testing.expectEqual([4]i32{ 240, 0, 0, 95 }, r.columns);
    // Folders saved before Keep Aligned existed get it.
    try std.testing.expect(State.parse("path /tmp/x\nview icons\n").aligned);
    try std.testing.expectEqual(Place{ .x = 10, .y = -4 }, r.icons.get("a b.txt").?);
    try std.testing.expectEqual(Place{ .x = 3, .y = 7 }, r.mini.get("line\nbreak\\x").?);
    try std.testing.expect(r.icons.get("line\nbreak\\x") == null);
}
