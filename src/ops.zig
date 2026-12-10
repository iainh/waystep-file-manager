//! File operations, each run on a worker thread so a large copy does not
//! stall the windows: copying, moving, linking, deleting, moving to the
//! Trash and back, and emptying it. A job counts what it has to do first,
//! so its window can show how far it has got, and asks the main thread
//! when a name is taken (replace, skip, keep both or stop), as Tracker's
//! copy does. The Trash follows the freedesktop Trash specification: the
//! home trash, or `.Trash-UID` at the top of another file system.

const std = @import("std");
const c = @import("c");

const gpa = std.heap.c_allocator;
const log = std.log.scoped(.ops);

pub const Kind = enum { copy, move, link, delete, trash, restore, empty_trash, duplicate };

pub const Answer = enum { replace, skip, keep_both, stop };

pub const Phase = enum { counting, running, asking, done };

pub const Job = struct {
    kind: Kind,
    sources: std.ArrayList([:0]u8) = .empty,
    dest: ?[:0]u8 = null,
    trash: Trash,

    mutex: c.pthread_mutex_t = undefined,
    cond: c.pthread_cond_t = undefined,
    phase: Phase = .counting,
    total_bytes: u64 = 0,
    done_bytes: u64 = 0,
    total_files: u64 = 0,
    done_files: u64 = 0,
    /// The name being worked on, for the job's window.
    current: [256]u8 = undefined,
    current_len: usize = 0,
    /// The name asked about, while `phase` is `asking`.
    conflict: [std.fs.max_path_bytes]u8 = undefined,
    conflict_len: usize = 0,
    conflict_is_dir: bool = false,
    answer: ?Answer = null,
    /// The answer to every later conflict, once the user says so.
    sticky: ?Answer = null,
    cancelled: bool = false,
    /// What went wrong, one line each (owned).
    errors: std.ArrayList([]u8) = .empty,
    /// The names made in `dest`, for selecting them once done (owned).
    made: std.ArrayList([:0]u8) = .empty,
    wake_fd: i32,
    thread: ?std.Thread = null,
    started_ms: i64,

    pub fn create(kind: Kind, sources: []const []const u8, dest: ?[]const u8, trash: Trash, wake_fd: i32) !*Job {
        const j = try gpa.create(Job);
        j.* = .{ .kind = kind, .trash = trash, .wake_fd = wake_fd, .started_ms = nowMs() };
        _ = c.pthread_mutex_init(&j.mutex, null);
        _ = c.pthread_cond_init(&j.cond, null);
        for (sources) |s| try j.sources.append(gpa, try gpa.dupeSentinel(u8, s, 0));
        if (dest) |d| j.dest = try gpa.dupeSentinel(u8, d, 0);
        return j;
    }

    pub fn start(j: *Job) !void {
        j.thread = try std.Thread.spawn(.{}, run, .{j});
    }

    /// Joins the finished thread and frees the job.
    pub fn destroy(j: *Job) void {
        if (j.thread) |t| t.join();
        for (j.sources.items) |s| gpa.free(s);
        j.sources.deinit(gpa);
        if (j.dest) |d| gpa.free(d);
        for (j.errors.items) |e| gpa.free(e);
        j.errors.deinit(gpa);
        for (j.made.items) |m| gpa.free(m);
        j.made.deinit(gpa);
        gpa.destroy(j);
    }

    pub fn lock(j: *Job) void {
        _ = c.pthread_mutex_lock(&j.mutex);
    }

    pub fn unlock(j: *Job) void {
        _ = c.pthread_mutex_unlock(&j.mutex);
    }

    /// Stops the job at the next file.
    pub fn cancel(j: *Job) void {
        j.lock();
        defer j.unlock();
        j.cancelled = true;
        if (j.phase == .asking) j.answer = .stop;
        _ = c.pthread_cond_signal(&j.cond);
    }

    /// Answers the question the job is waiting on.
    pub fn reply(j: *Job, a: Answer, for_all: bool) void {
        j.lock();
        defer j.unlock();
        j.answer = a;
        if (for_all) j.sticky = a;
        _ = c.pthread_cond_signal(&j.cond);
    }

    pub fn currentName(j: *Job) []const u8 {
        return j.current[0..j.current_len];
    }

    pub fn conflictName(j: *Job) []const u8 {
        return j.conflict[0..j.conflict_len];
    }

    /// What the job's window calls it.
    pub fn title(j: *const Job) []const u8 {
        return switch (j.kind) {
            .copy, .duplicate => "Copying",
            .move => "Moving",
            .link => "Making links",
            .delete => "Deleting",
            .trash => "Moving to Trash",
            .restore => "Restoring",
            .empty_trash => "Emptying Trash",
        };
    }

    // ---- the worker ----

    fn wake(j: *Job) void {
        const one: u64 = 1;
        _ = c.write(j.wake_fd, &one, 8);
    }

    fn setCurrent(j: *Job, path: []const u8) void {
        const name = std.fs.path.basename(path);
        j.lock();
        const n = @min(name.len, j.current.len);
        @memcpy(j.current[0..n], name[0..n]);
        j.current_len = n;
        j.unlock();
    }

    fn stopped(j: *Job) bool {
        j.lock();
        defer j.unlock();
        return j.cancelled;
    }

    fn fail(j: *Job, comptime fmt: []const u8, args: anytype) void {
        const msg = std.fmt.allocPrint(gpa, fmt, args) catch return;
        log.info("{s}", .{msg});
        j.lock();
        j.errors.append(gpa, msg) catch gpa.free(msg);
        j.unlock();
    }

    fn failErrno(j: *Job, what: []const u8, path: []const u8) void {
        j.fail("Cannot {s} {s}: {s}", .{ what, std.fs.path.basename(path), std.mem.span(c.strerror(std.c._errno().*)) });
    }

    fn progress(j: *Job, bytes: u64, files: u64) void {
        j.lock();
        j.done_bytes += bytes;
        j.done_files += files;
        j.unlock();
    }

    /// Asks what to do about `path`, which is taken.
    fn ask(j: *Job, path: []const u8, is_dir: bool) Answer {
        j.lock();
        defer j.unlock();
        if (j.sticky) |a| return a;
        const n = @min(path.len, j.conflict.len);
        @memcpy(j.conflict[0..n], path[0..n]);
        j.conflict_len = n;
        j.conflict_is_dir = is_dir;
        j.answer = null;
        j.phase = .asking;
        const one: u64 = 1;
        _ = c.write(j.wake_fd, &one, 8);
        while (j.answer == null and !j.cancelled) _ = c.pthread_cond_wait(&j.cond, &j.mutex);
        j.phase = .running;
        return j.answer orelse .stop;
    }

    fn run(j: *Job) void {
        defer {
            j.lock();
            j.phase = .done;
            j.unlock();
            j.wake();
        }
        // Counting, for the bar: bytes when data is copied, else files.
        for (j.sources.items) |s| {
            if (j.stopped()) return;
            var t: Totals = .{};
            const crosses = j.kind == .move and j.dest != null and !sameDevice(s, j.dest.?);
            if (j.kind == .copy or j.kind == .duplicate or crosses or j.kind == .delete or j.kind == .empty_trash) {
                count(s, &t, 0);
            } else t.files = 1;
            j.lock();
            j.total_bytes += t.bytes;
            j.total_files += t.files;
            j.unlock();
        }
        j.lock();
        j.phase = .running;
        j.unlock();
        j.wake();
        switch (j.kind) {
            .copy, .move, .link, .duplicate => j.transfer(),
            .delete, .empty_trash => for (j.sources.items) |s| {
                if (j.stopped()) return;
                j.remove(s);
            },
            .trash => for (j.sources.items) |s| {
                if (j.stopped()) return;
                j.setCurrent(s);
                j.trash.put(s) catch |e| j.fail("Cannot move {s} to the Trash: {t}", .{ std.fs.path.basename(s), e });
                j.progress(0, 1);
            },
            .restore => for (j.sources.items) |s| {
                if (j.stopped()) return;
                j.setCurrent(s);
                j.restoreOne(s);
                j.progress(0, 1);
            },
        }
        if (j.kind == .empty_trash) j.trash.clearInfo();
    }

    fn transfer(j: *Job) void {
        for (j.sources.items) |src| {
            if (j.stopped()) return;
            const dir = j.dest orelse (std.fs.path.dirname(src) orelse "/");
            const base = std.fs.path.basename(src);
            var dbuf: [std.fs.max_path_bytes]u8 = undefined;
            var dst = join(&dbuf, dir, base);
            if (j.kind != .link and isWithin(dir, src)) {
                j.fail("Cannot put {s} inside itself.", .{base});
                continue;
            }
            const same = std.mem.eql(u8, dst, src);
            if (j.kind == .move and same) continue;
            if (j.kind == .duplicate or (same and j.kind == .copy)) {
                dst = uniqueName(&dbuf, dir, base, " copy");
            } else if (same and j.kind == .link) {
                dst = uniqueName(&dbuf, dir, base, " link");
            } else if (exists(dst)) {
                const ans = j.ask(dst, isDirectory(dst));
                switch (ans) {
                    .stop => {
                        j.cancel();
                        return;
                    },
                    .skip => {
                        var t: Totals = .{};
                        count(src, &t, 0);
                        j.progress(t.bytes, t.files);
                        continue;
                    },
                    .keep_both => dst = uniqueName(&dbuf, dir, base, " copy"),
                    .replace => {
                        if (isDirectory(src) and isDirectory(dst) and j.kind != .link) {
                            // Folders merge, as Tracker's replace does.
                        } else j.removeQuiet(dst);
                    },
                }
            }
            var ok = true;
            switch (j.kind) {
                .link => {
                    j.setCurrent(src);
                    if (c.symlink(src.ptr, dst.ptr) != 0) {
                        j.failErrno("link", src);
                        ok = false;
                    }
                    j.progress(0, 1);
                },
                .move => {
                    j.setCurrent(src);
                    if (c.rename(src.ptr, dst.ptr) == 0) {
                        j.progress(0, 1);
                    } else if (std.c._errno().* == @backingInt(std.c.E.XDEV) or std.c._errno().* == @backingInt(std.c.E.NOTEMPTY) or std.c._errno().* == @backingInt(std.c.E.EXIST)) {
                        // Another file system, or merging folders: copy,
                        // then delete what copied.
                        ok = j.copyTree(src, dst, 0);
                        if (ok and !j.stopped()) j.removeQuiet(src);
                    } else {
                        j.failErrno("move", src);
                        ok = false;
                    }
                },
                else => ok = j.copyTree(src, dst, 0),
            }
            if (ok) {
                j.lock();
                j.made.append(gpa, gpa.dupeSentinel(u8, std.fs.path.basename(dst), 0) catch {
                    j.unlock();
                    continue;
                }) catch {};
                j.unlock();
            }
        }
    }

    /// Copies `src` to `dst`, a folder with all inside it.
    fn copyTree(j: *Job, src: [:0]const u8, dst: [:0]const u8, depth: u32) bool {
        if (j.stopped()) return false;
        if (depth > 256) {
            j.fail("{s} is nested too deeply.", .{std.fs.path.basename(src)});
            return false;
        }
        var st: c.struct_stat = undefined;
        if (c.lstat(src.ptr, &st) != 0) {
            j.failErrno("read", src);
            return false;
        }
        j.setCurrent(src);
        switch (st.st_mode & c.S_IFMT) {
            c.S_IFDIR => {
                if (c.mkdir(dst.ptr, 0o700) != 0 and std.c._errno().* != @backingInt(std.c.E.EXIST)) {
                    j.failErrno("make", dst);
                    return false;
                }
                j.progress(0, 1);
                const dh = c.opendir(src.ptr) orelse {
                    j.failErrno("read", src);
                    return false;
                };
                defer _ = c.closedir(dh);
                var ok = true;
                while (c.readdir(dh)) |de| {
                    const name = std.mem.span(@as([*:0]const u8, @ptrCast(&de.*.d_name)));
                    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
                    var sb: [std.fs.max_path_bytes]u8 = undefined;
                    var db: [std.fs.max_path_bytes]u8 = undefined;
                    const s2 = join(&sb, src, name);
                    const d2 = join(&db, dst, name);
                    if (exists(d2) and !isDirectory(d2)) j.removeQuiet(d2);
                    if (!j.copyTree(s2, d2, depth + 1)) ok = false;
                    if (j.stopped()) return false;
                }
                _ = c.chmod(dst.ptr, st.st_mode & 0o7777);
                setTimes(dst, &st, false);
                return ok;
            },
            c.S_IFLNK => {
                var lbuf: [std.fs.max_path_bytes:0]u8 = undefined;
                const n = c.readlink(src.ptr, &lbuf, lbuf.len - 1);
                if (n < 0) {
                    j.failErrno("read", src);
                    return false;
                }
                lbuf[@intCast(n)] = 0;
                if (c.symlink(&lbuf, dst.ptr) != 0) {
                    j.failErrno("copy", src);
                    return false;
                }
                setTimes(dst, &st, true);
                j.progress(0, 1);
                return true;
            },
            c.S_IFREG => return j.copyFile(src, dst, &st),
            else => {
                j.fail("{s} is a special file and was not copied.", .{std.fs.path.basename(src)});
                j.progress(0, 1);
                return false;
            },
        }
    }

    fn copyFile(j: *Job, src: [:0]const u8, dst: [:0]const u8, st: *const c.struct_stat) bool {
        const in = c.open(src.ptr, c.O_RDONLY | c.O_CLOEXEC);
        if (in < 0) {
            j.failErrno("read", src);
            return false;
        }
        defer _ = c.close(in);
        const out = c.open(dst.ptr, c.O_WRONLY | c.O_CREAT | c.O_TRUNC | c.O_CLOEXEC, @as(c_uint, 0o600));
        if (out < 0) {
            j.failErrno("write", dst);
            return false;
        }
        var ok = true;
        var use_range = true;
        var buf: [1 << 16]u8 = undefined;
        while (true) {
            if (j.stopped()) {
                ok = false;
                break;
            }
            var n: isize = -1;
            if (use_range) {
                n = c.copy_file_range(in, null, out, null, 1 << 22, 0);
                if (n < 0) {
                    // Not across these file systems: copy by hand.
                    use_range = false;
                    continue;
                }
            } else {
                n = c.read(in, &buf, buf.len);
                if (n > 0) {
                    var off: usize = 0;
                    while (off < @as(usize, @intCast(n))) {
                        const w = c.write(out, @as([*]u8, &buf) + off, @as(usize, @intCast(n)) - off);
                        if (w <= 0) {
                            n = -1;
                            break;
                        }
                        off += @intCast(w);
                    }
                }
            }
            if (n == 0) break;
            if (n < 0) {
                j.failErrno("copy", src);
                ok = false;
                break;
            }
            j.progress(@intCast(n), 0);
        }
        _ = c.fchmod(out, st.st_mode & 0o7777);
        if (c.close(out) != 0) ok = false;
        if (!ok) {
            _ = c.unlink(dst.ptr);
            return false;
        }
        setTimes(dst, st, false);
        j.progress(0, 1);
        return true;
    }

    fn remove(j: *Job, path: [:0]const u8) void {
        j.setCurrent(path);
        if (!j.removeTree(path, 0)) return;
    }

    /// Removes `path` and all in it, counting each file.
    fn removeTree(j: *Job, path: [:0]const u8, depth: u32) bool {
        if (j.stopped() or depth > 256) return false;
        var st: c.struct_stat = undefined;
        if (c.lstat(path.ptr, &st) != 0) return true;
        if ((st.st_mode & c.S_IFMT) == c.S_IFDIR) {
            if (c.opendir(path.ptr)) |dh| {
                defer _ = c.closedir(dh);
                while (c.readdir(dh)) |de| {
                    const name = std.mem.span(@as([*:0]const u8, @ptrCast(&de.*.d_name)));
                    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
                    var b: [std.fs.max_path_bytes]u8 = undefined;
                    if (!j.removeTree(join(&b, path, name), depth + 1)) return false;
                }
            }
            if (c.rmdir(path.ptr) != 0) {
                j.failErrno("delete", path);
                return false;
            }
        } else {
            if (c.unlink(path.ptr) != 0) {
                j.failErrno("delete", path);
                return false;
            }
            j.progress(@intCast(st.st_size), 0);
        }
        j.progress(0, 1);
        return true;
    }

    /// Removes `path` without counting it (a replaced file).
    fn removeQuiet(j: *Job, path: [:0]const u8) void {
        _ = j;
        removeAll(path, 0);
    }

    fn restoreOne(j: *Job, path: [:0]const u8) void {
        var obuf: [std.fs.max_path_bytes]u8 = undefined;
        const orig = j.trash.originalPath(path, &obuf) orelse {
            j.fail("{s} does not say where it came from.", .{std.fs.path.basename(path)});
            return;
        };
        var dst = orig;
        var ubuf: [std.fs.max_path_bytes]u8 = undefined;
        if (exists(orig)) {
            switch (j.ask(orig, isDirectory(orig))) {
                .stop => return j.cancel(),
                .skip => return,
                .keep_both => dst = uniqueName(&ubuf, std.fs.path.dirname(orig) orelse "/", std.fs.path.basename(orig), " restored"),
                .replace => removeAll(orig, 0),
            }
        }
        if (std.fs.path.dirname(dst)) |d| {
            var pb: [std.fs.max_path_bytes:0]u8 = undefined;
            const dz = std.fmt.bufPrintSentinel(&pb, "{s}", .{d}, 0) catch return;
            @import("state.zig").makePath(dz);
        }
        if (c.rename(path.ptr, dst.ptr) != 0) {
            if (std.c._errno().* == @backingInt(std.c.E.XDEV)) {
                if (j.copyTree(path, dst, 0)) removeAll(path, 0) else return;
            } else return j.failErrno("restore", path);
        }
        j.trash.forget(path);
    }
};

const Totals = struct { bytes: u64 = 0, files: u64 = 0 };

fn count(path: [:0]const u8, t: *Totals, depth: u32) void {
    if (depth > 256) return;
    var st: c.struct_stat = undefined;
    if (c.lstat(path.ptr, &st) != 0) return;
    t.files += 1;
    if ((st.st_mode & c.S_IFMT) == c.S_IFREG) t.bytes += @intCast(st.st_size);
    if ((st.st_mode & c.S_IFMT) != c.S_IFDIR) return;
    const dh = c.opendir(path.ptr) orelse return;
    defer _ = c.closedir(dh);
    while (c.readdir(dh)) |de| {
        const name = std.mem.span(@as([*:0]const u8, @ptrCast(&de.*.d_name)));
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
        var b: [std.fs.max_path_bytes]u8 = undefined;
        count(join(&b, path, name), t, depth + 1);
    }
}

/// The size of everything in `path` and how many items, for Get Info.
pub fn measure(path: [:0]const u8) struct { bytes: u64, files: u64 } {
    var t: Totals = .{};
    count(path, &t, 0);
    return .{ .bytes = t.bytes, .files = t.files -| 1 };
}

fn removeAll(path: [:0]const u8, depth: u32) void {
    if (depth > 256) return;
    var st: c.struct_stat = undefined;
    if (c.lstat(path.ptr, &st) != 0) return;
    if ((st.st_mode & c.S_IFMT) == c.S_IFDIR) {
        if (c.opendir(path.ptr)) |dh| {
            defer _ = c.closedir(dh);
            while (c.readdir(dh)) |de| {
                const name = std.mem.span(@as([*:0]const u8, @ptrCast(&de.*.d_name)));
                if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
                var b: [std.fs.max_path_bytes]u8 = undefined;
                removeAll(join(&b, path, name), depth + 1);
            }
        }
        _ = c.rmdir(path.ptr);
    } else _ = c.unlink(path.ptr);
}

fn setTimes(path: [:0]const u8, st: *const c.struct_stat, link: bool) void {
    const ts = [2]c.struct_timespec{ st.st_atim, st.st_mtim };
    _ = c.utimensat(c.AT_FDCWD, path.ptr, &ts, if (link) c.AT_SYMLINK_NOFOLLOW else 0);
}

pub fn join(buf: []u8, dir: []const u8, name: []const u8) [:0]const u8 {
    const sep: []const u8 = if (dir.len > 0 and dir[dir.len - 1] == '/') "" else "/";
    return std.fmt.bufPrintSentinel(buf, "{s}{s}{s}", .{ dir, sep, name }, 0) catch "";
}

pub fn exists(path: [:0]const u8) bool {
    var st: c.struct_stat = undefined;
    return c.lstat(path.ptr, &st) == 0;
}

pub fn isDirectory(path: [:0]const u8) bool {
    var st: c.struct_stat = undefined;
    return c.stat(path.ptr, &st) == 0 and (st.st_mode & c.S_IFMT) == c.S_IFDIR;
}

fn sameDevice(a: [:0]const u8, b: [:0]const u8) bool {
    var sa: c.struct_stat = undefined;
    var sb: c.struct_stat = undefined;
    if (c.lstat(a.ptr, &sa) != 0 or c.stat(b.ptr, &sb) != 0) return true;
    return sa.st_dev == sb.st_dev;
}

/// Whether `dir` is `path` or inside it.
pub fn isWithin(dir: []const u8, path: []const u8) bool {
    if (!std.mem.startsWith(u8, dir, path)) return false;
    return dir.len == path.len or dir[path.len] == '/' or std.mem.eql(u8, path, "/");
}

/// A name in `dir` not yet taken: "name copy.ext", then "name copy 2.ext".
/// The extension stays at the end, so the copy still opens the same way.
pub fn uniqueName(buf: []u8, dir: []const u8, name: []const u8, suffix: []const u8) [:0]const u8 {
    var stem = name;
    var ext: []const u8 = "";
    if (std.mem.lastIndexOfScalar(u8, name, '.')) |dot| if (dot > 0) {
        stem = name[0..dot];
        ext = name[dot..];
    };
    var n: u32 = 1;
    while (n < 10000) : (n += 1) {
        var nb: [512]u8 = undefined;
        const candidate = if (n == 1)
            std.fmt.bufPrint(&nb, "{s}{s}{s}", .{ stem, suffix, ext }) catch return ""
        else
            std.fmt.bufPrint(&nb, "{s}{s} {d}{s}", .{ stem, suffix, n, ext }) catch return "";
        const p = join(buf, dir, candidate);
        if (!exists(p)) return p;
    }
    return join(buf, dir, name);
}

fn nowMs() i64 {
    var ts: c.struct_timespec = undefined;
    _ = c.clock_gettime(c.CLOCK_MONOTONIC, &ts);
    return @as(i64, ts.tv_sec) * 1000 + @divTrunc(ts.tv_nsec, 1_000_000);
}

pub fn monotonicMs() i64 {
    return nowMs();
}

/// The freedesktop Trash: where things go and how they come back.
pub const Trash = struct {
    /// The home trash, such as ~/.local/share/Trash (owned).
    home: [:0]const u8,
    uid: u32,

    pub fn init(env: *const std.process.Environ.Map, home_dir: []const u8) Trash {
        const data = if (env.get("XDG_DATA_HOME")) |x| (if (x.len > 0 and x[0] == '/') x else null) else null;
        const home = if (data) |d|
            std.fmt.allocPrintSentinel(gpa, "{s}/Trash", .{d}, 0) catch unreachable
        else
            std.fmt.allocPrintSentinel(gpa, "{s}/.local/share/Trash", .{home_dir}, 0) catch unreachable;
        return .{ .home = home, .uid = c.getuid() };
    }

    /// The home trash's files folder, where the Trash window looks.
    pub fn filesDir(t: *const Trash, buf: []u8) [:0]const u8 {
        return join(buf, t.home, "files");
    }

    /// The trash for `path`: the home trash when it is on the same file
    /// system, else `.Trash-UID` at the top of the path's file system.
    /// `top` is set for the second, which names files relative to it.
    fn trashFor(t: *const Trash, path: [:0]const u8, buf: []u8, top: *?[]const u8, top_buf: []u8) ![:0]const u8 {
        var hs: c.struct_stat = undefined;
        var ps: c.struct_stat = undefined;
        if (c.lstat(path.ptr, &ps) != 0) return error.Missing;
        @import("state.zig").makePath(t.home);
        if (c.stat(t.home.ptr, &hs) == 0 and hs.st_dev == ps.st_dev) {
            top.* = null;
            return std.fmt.bufPrintSentinel(buf, "{s}", .{t.home}, 0);
        }
        // Walk up while the device stays the same.
        var dir: []const u8 = std.fs.path.dirname(path) orelse "/";
        while (true) {
            const parent = std.fs.path.dirname(dir) orelse break;
            var pb: [std.fs.max_path_bytes]u8 = undefined;
            const pz = std.fmt.bufPrintSentinel(&pb, "{s}", .{parent}, 0) catch break;
            var st: c.struct_stat = undefined;
            if (c.stat(pz.ptr, &st) != 0 or st.st_dev != ps.st_dev) break;
            dir = parent;
        }
        const tp = try std.fmt.bufPrint(top_buf, "{s}", .{dir});
        top.* = tp;
        return std.fmt.bufPrintSentinel(buf, "{s}/.Trash-{d}", .{ if (std.mem.eql(u8, tp, "/")) "" else tp, t.uid }, 0);
    }

    /// Moves `path` to its trash and writes its info file.
    pub fn put(t: *const Trash, path: [:0]const u8) !void {
        var tb: [std.fs.max_path_bytes]u8 = undefined;
        var topb: [std.fs.max_path_bytes]u8 = undefined;
        var top: ?[]const u8 = null;
        const dir = try t.trashFor(path, &tb, &top, &topb);
        var fb: [std.fs.max_path_bytes]u8 = undefined;
        var ib: [std.fs.max_path_bytes]u8 = undefined;
        const files = join(&fb, dir, "files");
        const info = join(&ib, dir, "info");
        @import("state.zig").makePath(files);
        @import("state.zig").makePath(info);
        _ = c.chmod(dir.ptr, 0o700);
        // The name: the file's own, else with a number, claimed by making
        // its info file exclusively.
        const base = std.fs.path.basename(path);
        var name_buf: [300]u8 = undefined;
        var info_path_buf: [std.fs.max_path_bytes]u8 = undefined;
        var n: u32 = 1;
        var info_path: [:0]const u8 = undefined;
        var name: []const u8 = undefined;
        var fd: c_int = -1;
        while (n < 10000) : (n += 1) {
            name = if (n == 1) base else try std.fmt.bufPrint(&name_buf, "{s}.{d}", .{ base, n });
            var tmp: [320]u8 = undefined;
            info_path = join(&info_path_buf, info, try std.fmt.bufPrint(&tmp, "{s}.trashinfo", .{name}));
            var fbuf: [std.fs.max_path_bytes]u8 = undefined;
            if (exists(join(&fbuf, files, name))) continue;
            fd = c.open(info_path.ptr, c.O_WRONLY | c.O_CREAT | c.O_EXCL | c.O_CLOEXEC, @as(c_uint, 0o600));
            if (fd >= 0) break;
            if (std.c._errno().* != @backingInt(std.c.E.EXIST)) return error.CannotWriteInfo;
        }
        if (fd < 0) return error.CannotWriteInfo;
        var text: std.Io.Writer.Allocating = .init(gpa);
        defer text.deinit();
        const rel = if (top) |tp| (if (std.mem.eql(u8, tp, "/")) path[1..] else path[tp.len + 1 ..]) else path;
        try text.writer.writeAll("[Trash Info]\nPath=");
        try percentEncode(&text.writer, rel);
        var now: c.time_t = c.time(null);
        var tm: c.struct_tm = undefined;
        _ = c.localtime_r(&now, &tm);
        var db: [32]u8 = undefined;
        const dn = c.strftime(&db, db.len, "%Y-%m-%dT%H:%M:%S", &tm);
        try text.writer.print("\nDeletionDate={s}\n", .{db[0..dn]});
        const data = text.written();
        _ = c.write(fd, data.ptr, data.len);
        _ = c.close(fd);
        var dest_buf: [std.fs.max_path_bytes]u8 = undefined;
        const dest = join(&dest_buf, files, name);
        if (c.rename(path.ptr, dest.ptr) != 0) {
            _ = c.unlink(info_path.ptr);
            return error.CannotMove;
        }
    }

    /// The info file of a trashed file `path` (in some trash's files).
    fn infoOf(path: []const u8, buf: []u8) ?[:0]const u8 {
        const files_dir = std.fs.path.dirname(path) orelse return null;
        const trash_dir = std.fs.path.dirname(files_dir) orelse return null;
        return std.fmt.bufPrintSentinel(buf, "{s}/info/{s}.trashinfo", .{ trash_dir, std.fs.path.basename(path) }, 0) catch null;
    }

    /// Where a trashed file came from.
    pub fn originalPath(t: *const Trash, path: []const u8, buf: []u8) ?[:0]const u8 {
        _ = t;
        var ib: [std.fs.max_path_bytes]u8 = undefined;
        const info = infoOf(path, &ib) orelse return null;
        var data_buf: [8192]u8 = undefined;
        const fd = c.open(info.ptr, c.O_RDONLY | c.O_CLOEXEC);
        if (fd < 0) return null;
        const n = c.read(fd, &data_buf, data_buf.len);
        _ = c.close(fd);
        if (n <= 0) return null;
        const data = data_buf[0..@intCast(n)];
        const raw = @import("apps.zig").groupValue(data, "Trash Info", "Path") orelse return null;
        var decoded: [std.fs.max_path_bytes]u8 = undefined;
        const p = percentDecode(raw, &decoded) orelse return null;
        if (p.len > 0 and p[0] == '/') return std.fmt.bufPrintSentinel(buf, "{s}", .{p}, 0) catch null;
        // Relative to the top of the trash's file system.
        const files_dir = std.fs.path.dirname(path) orelse return null;
        const trash_dir = std.fs.path.dirname(files_dir) orelse return null;
        const top = std.fs.path.dirname(trash_dir) orelse "/";
        return join(buf, top, p);
    }

    /// The deletion date of a trashed file, as written.
    pub fn deletionDate(path: []const u8, buf: []u8) ?[]const u8 {
        var ib: [std.fs.max_path_bytes]u8 = undefined;
        const info = infoOf(path, &ib) orelse return null;
        var data_buf: [8192]u8 = undefined;
        const fd = c.open(info.ptr, c.O_RDONLY | c.O_CLOEXEC);
        if (fd < 0) return null;
        const n = c.read(fd, &data_buf, data_buf.len);
        _ = c.close(fd);
        if (n <= 0) return null;
        const v = @import("apps.zig").groupValue(data_buf[0..@intCast(n)], "Trash Info", "DeletionDate") orelse return null;
        const k = @min(v.len, buf.len);
        @memcpy(buf[0..k], v[0..k]);
        return buf[0..k];
    }

    /// Removes a restored or deleted file's info file.
    fn forget(t: *const Trash, path: []const u8) void {
        _ = t;
        var ib: [std.fs.max_path_bytes]u8 = undefined;
        const info = infoOf(path, &ib) orelse return;
        _ = c.unlink(info.ptr);
    }

    /// After emptying: info files whose file is gone are removed.
    fn clearInfo(t: *const Trash) void {
        var ib: [std.fs.max_path_bytes]u8 = undefined;
        const info = join(&ib, t.home, "info");
        const dh = c.opendir(info.ptr) orelse return;
        defer _ = c.closedir(dh);
        while (c.readdir(dh)) |de| {
            const name = std.mem.span(@as([*:0]const u8, @ptrCast(&de.*.d_name)));
            if (!std.mem.endsWith(u8, name, ".trashinfo")) continue;
            var fb: [std.fs.max_path_bytes]u8 = undefined;
            var files_buf: [std.fs.max_path_bytes]u8 = undefined;
            const f = join(&fb, t.filesDir(&files_buf), name[0 .. name.len - ".trashinfo".len]);
            if (exists(f)) continue;
            var pb: [std.fs.max_path_bytes]u8 = undefined;
            _ = c.unlink(join(&pb, info, name).ptr);
        }
    }

    /// Whether the home trash holds anything.
    pub fn isEmpty(t: *const Trash) bool {
        var fb: [std.fs.max_path_bytes]u8 = undefined;
        const dh = c.opendir(t.filesDir(&fb).ptr) orelse return true;
        defer _ = c.closedir(dh);
        while (c.readdir(dh)) |de| {
            const name = std.mem.span(@as([*:0]const u8, @ptrCast(&de.*.d_name)));
            if (!std.mem.eql(u8, name, ".") and !std.mem.eql(u8, name, "..")) return false;
        }
        return true;
    }
};

/// Percent-encodes a path as a URI path: everything but unreserved
/// characters and '/'.
pub fn percentEncode(w: *std.Io.Writer, s: []const u8) !void {
    for (s) |ch| {
        if (std.ascii.isAlphanumeric(ch) or std.mem.indexOfScalar(u8, "-._~/", ch) != null) {
            try w.writeByte(ch);
        } else try w.print("%{X:0>2}", .{ch});
    }
}

pub fn percentDecode(s: []const u8, buf: []u8) ?[]const u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (n >= buf.len) return null;
        if (s[i] == '%' and i + 2 < s.len) {
            buf[n] = std.fmt.parseInt(u8, s[i + 1 .. i + 3], 16) catch return null;
            i += 2;
        } else buf[n] = s[i];
        n += 1;
    }
    return buf[0..n];
}

/// A text/uri-list of `paths`, owned by the caller.
pub fn uriList(paths: []const []const u8) []u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    for (paths) |p| {
        out.writer.writeAll("file://") catch {};
        percentEncode(&out.writer, p) catch {};
        out.writer.writeAll("\r\n") catch {};
    }
    return out.toOwnedSlice() catch &.{};
}

/// The local paths of a text/uri-list (owned list of owned paths).
pub fn parseUriList(data: []const u8) std.ArrayList([:0]u8) {
    var out: std.ArrayList([:0]u8) = .empty;
    var lines = std.mem.tokenizeAny(u8, data, "\r\n");
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t");
        if (line.len == 0 or line[0] == '#') continue;
        var p = line;
        if (std.mem.startsWith(u8, p, "file://")) {
            p = p[7..];
            // A host part: file://host/path.
            if (p.len > 0 and p[0] != '/') p = p[(std.mem.indexOfScalar(u8, p, '/') orelse continue)..];
        } else if (p[0] != '/') continue;
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const d = percentDecode(p, &buf) orelse continue;
        out.append(gpa, gpa.dupeSentinel(u8, d, 0) catch continue) catch {};
    }
    return out;
}

test "uri lists" {
    const paths = [_][]const u8{ "/tmp/a b/ü.txt", "/x%y" };
    const list = uriList(&paths);
    defer gpa.free(list);
    try std.testing.expectEqualStrings("file:///tmp/a%20b/%C3%BC.txt\r\nfile:///x%25y\r\n", list);
    var back = parseUriList(list);
    defer {
        for (back.items) |p| gpa.free(p);
        back.deinit(gpa);
    }
    try std.testing.expectEqual(@as(usize, 2), back.items.len);
    try std.testing.expectEqualStrings(paths[0], back.items[0]);
    try std.testing.expectEqualStrings(paths[1], back.items[1]);
}

test "unique names and nesting" {
    try std.testing.expect(isWithin("/a/b/c", "/a/b"));
    try std.testing.expect(!isWithin("/a/bc", "/a/b"));
    try std.testing.expect(isWithin("/a/b", "/a/b"));
}

fn waitJob(j: *Job) void {
    while (true) {
        j.lock();
        const done = j.phase == .done;
        j.unlock();
        if (done) return;
        std.Thread.yield() catch {};
    }
}

test "copy, move, trash and restore" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.createDir(io, "src", .default_dir);
    try tmp.dir.createDir(io, "src/inner", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "src/inner/f.txt", .data = "data" });
    try tmp.dir.createDir(io, "dst", .default_dir);
    var rb: [std.fs.max_path_bytes]u8 = undefined;
    const rn = try tmp.dir.realPath(io, &rb);
    const root = rb[0..rn];
    var b1: [std.fs.max_path_bytes]u8 = undefined;
    var b2: [std.fs.max_path_bytes]u8 = undefined;
    const src = join(&b1, root, "src");
    const dst = join(&b2, root, "dst");
    const efd = c.eventfd(0, c.EFD_CLOEXEC | c.EFD_NONBLOCK);
    defer _ = c.close(efd);
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    var hb: [std.fs.max_path_bytes]u8 = undefined;
    try env.put("XDG_DATA_HOME", join(&hb, root, "data"));
    const trash = Trash.init(&env, root);
    defer gpa.free(trash.home);

    // Copy twice: the second asks, and keeping both makes "src copy".
    var j = try Job.create(.copy, &.{src}, dst, trash, efd);
    try j.start();
    waitJob(j);
    try std.testing.expectEqual(@as(usize, 0), j.errors.items.len);
    j.destroy();
    const data = try tmp.dir.readFileAlloc(io, "dst/src/inner/f.txt", std.testing.allocator, .limited(100));
    defer std.testing.allocator.free(data);
    try std.testing.expectEqualStrings("data", data);
    j = try Job.create(.copy, &.{src}, dst, trash, efd);
    j.sticky = .keep_both;
    try j.start();
    waitJob(j);
    try std.testing.expectEqualStrings("src copy", j.made.items[0]);
    j.destroy();

    // Duplicate in place, then trash the duplicate and restore it.
    var b3: [std.fs.max_path_bytes]u8 = undefined;
    j = try Job.create(.trash, &.{join(&b3, root, "dst/src copy")}, null, trash, efd);
    try j.start();
    waitJob(j);
    try std.testing.expectEqual(@as(usize, 0), j.errors.items.len);
    j.destroy();
    try std.testing.expect(!exists(join(&b3, root, "dst/src copy")));
    var b4: [std.fs.max_path_bytes]u8 = undefined;
    const trashed = join(&b4, root, "data/Trash/files/src copy");
    try std.testing.expect(exists(trashed));
    var ob: [std.fs.max_path_bytes]u8 = undefined;
    try std.testing.expectEqualStrings(join(&b3, root, "dst/src copy"), trash.originalPath(trashed, &ob).?);
    j = try Job.create(.restore, &.{trashed}, null, trash, efd);
    try j.start();
    waitJob(j);
    j.destroy();
    try std.testing.expect(exists(join(&b3, root, "dst/src copy/inner/f.txt")));
    try std.testing.expect(trash.isEmpty());

    // Moving a folder into itself is refused.
    j = try Job.create(.move, &.{src}, join(&b3, root, "src/inner"), trash, efd);
    try j.start();
    waitJob(j);
    try std.testing.expectEqual(@as(usize, 1), j.errors.items.len);
    j.destroy();
}
