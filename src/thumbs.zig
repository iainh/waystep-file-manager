//! Thumbnails of pictures for the icon views, made on a worker thread so a
//! folder of large pictures does not stall the windows, and kept where the
//! freedesktop thumbnail specification keeps them, shared with other file
//! managers: $XDG_CACHE_HOME/thumbnails/normal, named by the MD5 of the
//! file's URI. A cached thumbnail older than its file is made again.

const std = @import("std");
const c = @import("c");
const raster = @import("toolkit").raster;
const ops = @import("ops.zig");
const icons = @import("icons.zig");

const gpa = std.heap.c_allocator;

/// The specification's "normal" size.
pub const size = 128;

const State = enum { queued, ready, failed };
const Item = struct { state: State = .queued, image: ?*raster.Image = null, mtime: i64 };

pub const Thumbs = struct {
    mutex: c.pthread_mutex_t = undefined,
    cond: c.pthread_cond_t = undefined,
    /// Every picture asked for, by path (owned).
    items: std.StringHashMapUnmanaged(Item) = .empty,
    /// Paths to make, as keys of `items`; the newest first.
    queue: std.ArrayList([]const u8) = .empty,
    wake_fd: i32,
    dir: [:0]u8,
    thread: ?std.Thread = null,

    pub fn init(t: *Thumbs, wake_fd: i32, env: *const std.process.Environ.Map, home: []const u8) void {
        const base = if (env.get("XDG_CACHE_HOME")) |x| (if (x.len > 0 and x[0] == '/') x else null) else null;
        const dir = if (base) |b|
            std.fmt.allocPrintSentinel(gpa, "{s}/thumbnails/normal", .{b}, 0) catch unreachable
        else
            std.fmt.allocPrintSentinel(gpa, "{s}/.cache/thumbnails/normal", .{home}, 0) catch unreachable;
        t.* = .{ .wake_fd = wake_fd, .dir = dir };
        _ = c.pthread_mutex_init(&t.mutex, null);
        _ = c.pthread_cond_init(&t.cond, null);
        @import("state.zig").makePath(dir);
        _ = c.chmod(dir.ptr, 0o700);
    }

    /// The thumbnail of `path` (modified at `mtime`) once made; null until
    /// then, and it is made soon. Valid while the program runs.
    pub fn get(t: *Thumbs, path: []const u8, mtime: i64) ?*raster.Image {
        _ = c.pthread_mutex_lock(&t.mutex);
        defer _ = c.pthread_mutex_unlock(&t.mutex);
        if (t.items.getPtr(path)) |item| {
            if (item.mtime == mtime) return item.image;
            // Changed since: make it again.
            if (item.state == .queued) return null;
            item.* = .{ .mtime = mtime, .image = item.image };
            t.queue.append(gpa, t.items.getKey(path).?) catch {};
            _ = c.pthread_cond_signal(&t.cond);
            return item.image;
        }
        const key = gpa.dupe(u8, path) catch return null;
        t.items.put(gpa, key, .{ .mtime = mtime }) catch {
            gpa.free(key);
            return null;
        };
        t.queue.append(gpa, key) catch {};
        if (t.thread == null) t.thread = std.Thread.spawn(.{}, work, .{t}) catch null;
        _ = c.pthread_cond_signal(&t.cond);
        return null;
    }

    fn work(t: *Thumbs) void {
        while (true) {
            _ = c.pthread_mutex_lock(&t.mutex);
            while (t.queue.items.len == 0) _ = c.pthread_cond_wait(&t.cond, &t.mutex);
            const path = t.queue.pop().?;
            const mtime = t.items.get(path).?.mtime;
            _ = c.pthread_mutex_unlock(&t.mutex);

            const img = t.make(path, mtime);

            _ = c.pthread_mutex_lock(&t.mutex);
            const item = t.items.getPtr(path).?;
            if (item.mtime == mtime) {
                // An older image stays valid: windows may be drawing it.
                if (img != null) item.image = img;
                item.state = if (img != null) .ready else .failed;
            } else if (img) |i| i.release();
            _ = c.pthread_mutex_unlock(&t.mutex);
            const one: u64 = 1;
            _ = c.write(t.wake_fd, &one, 8);
        }
    }

    fn make(t: *Thumbs, path: []const u8, mtime: i64) ?*raster.Image {
        var ubuf: std.Io.Writer.Allocating = .init(gpa);
        defer ubuf.deinit();
        ubuf.writer.writeAll("file://") catch return null;
        ops.percentEncode(&ubuf.writer, path) catch return null;
        const uri = ubuf.written();
        var digest: [16]u8 = undefined;
        std.crypto.hash.Md5.hash(uri, &digest, .{});
        var cbuf: [std.fs.max_path_bytes]u8 = undefined;
        const cached = std.fmt.bufPrintSentinel(&cbuf, "{s}/{x}.png", .{ t.dir, &digest }, 0) catch return null;
        var st: c.struct_stat = undefined;
        if (c.stat(cached.ptr, &st) == 0 and st.st_mtim.tv_sec >= mtime) {
            if (load(cached, size)) |img| return img;
        }
        if (std.mem.startsWith(u8, path, t.dir)) return null;
        const z = gpa.dupeSentinel(u8, path, 0) catch return null;
        defer gpa.free(z);
        var w: c_int = 0;
        var h: c_int = 0;
        const data = c.fm_image_load_scaled(z.ptr, size, size, &w, &h) orelse return null;
        const uriz = gpa.dupeSentinel(u8, uri, 0) catch {
            c.free(data);
            return null;
        };
        defer gpa.free(uriz);
        _ = c.fm_thumbnail_save(cached.ptr, data, w, h, uriz.ptr, mtime);
        return icons.fromRgba(data, @intCast(w), @intCast(h));
    }
};

fn load(path: [:0]const u8, max: c_int) ?*raster.Image {
    var w: c_int = 0;
    var h: c_int = 0;
    const data = c.fm_image_load_scaled(path.ptr, max, max, &w, &h) orelse return null;
    return icons.fromRgba(data, @intCast(w), @intCast(h));
}
