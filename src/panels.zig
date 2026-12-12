//! The file manager's panels, drawn with WINGs widgets the way NeXT's
//! panels look: alert panels with the icon, a bold title and the buttons
//! at the bottom right; Get Info (Tracker's info window: kind, size,
//! where, dates, permissions and the application that opens it); and the
//! progress panel of a copy, move or deletion, which asks what to do when
//! a name is taken.
//!
//! A job's panel shows only when the job takes more than a moment, so
//! quick copies do not flash a window.

const std = @import("std");
const c = @import("c");
const toolkit = @import("toolkit");
const ui = toolkit.ui;
const pal = ui.Palette.default;
const raster = toolkit.raster;
const display = @import("display.zig");
const Id = ui.Id;
const Ui = ui.Context;
const Rect = ui.Rect;
const app_mod = @import("app.zig");
const App = app_mod.App;
const ops = @import("ops.zig");
const folder_mod = @import("folder.zig");
const mime_mod = @import("mime.zig");

const gpa = std.heap.c_allocator;

/// How long a job runs before its panel shows.
const job_delay_ms = 400;

/// A job run when an alert's last (default) button is chosen.
pub const Then = struct { kind: ops.Kind, paths: []const []const u8 };

const Alert = struct {
    title: []u8,
    message: []u8,
    buttons: std.ArrayList([]u8) = .empty,
    then_kind: ?ops.Kind = null,
    then_paths: std.ArrayList([]u8) = .empty,
};

/// What a folder's size is, counted on a worker thread. Shared with the
/// thread: whichever lets go last frees it.
const Measure = struct {
    refs: std.atomic.Value(u32) = .init(2),
    done: std.atomic.Value(bool) = .init(false),
    bytes: u64 = 0,
    files: u64 = 0,
    path: [:0]u8,
    wake_fd: i32,

    fn run(m: *Measure) void {
        const r = ops.measure(m.path);
        m.bytes = r.bytes;
        m.files = r.files;
        m.done.store(true, .release);
        const one: u64 = 1;
        _ = c.write(m.wake_fd, &one, 8);
        m.release();
    }

    fn release(m: *Measure) void {
        if (m.refs.fetchSub(1, .acq_rel) != 1) return;
        gpa.free(m.path);
        gpa.destroy(m);
    }
};

const Info = struct {
    arena: std.heap.ArenaAllocator,
    path: [:0]u8,
    st: c.struct_stat,
    lst: c.struct_stat,
    mime: []const u8,
    icon: *raster.Image,
    measure: ?*Measure = null,
    perms: [9]bool = @splat(false),
    /// The applications that open the file, the default first.
    app_names: [][]const u8 = &.{},
    app_ids: [][]const u8 = &.{},
    app_choice: usize = 0,
    link_target: ?[]const u8 = null,
    free: ?[2]u64 = null,
};

const Job = struct {
    job: *ops.Job,
    started: i64,
    /// The panel was closed: the job was stopped, and it is not shown again.
    dismissed: bool = false,
    for_all: bool = false,
};

pub const Data = union(enum) { alert: Alert, info: Info, job: Job };

pub const Panel = struct {
    app: *App,
    surface: ?*display.Surface = null,
    ui: Ui,
    data: Data,
    width: i32,
    height: i32,
    closing: bool = false,

    fn create(app: *App, data: Data, width: i32, height: i32) ?*Panel {
        const p = gpa.create(Panel) catch return null;
        p.* = .{
            .app = app,
            .ui = Ui.init(gpa, app.style.lib, app.style.config) catch {
                gpa.destroy(p);
                return null;
            },
            .data = data,
            .width = width,
            .height = height,
        };
        app.panels.append(gpa, p) catch {
            gpa.destroy(p);
            return null;
        };
        return p;
    }

    fn show(p: *Panel, title: []const u8) void {
        if (p.surface != null) return;
        p.surface = p.app.disp.window(.{
            .ctx = p,
            .paint = paint,
            .input = input,
            .close = onClose,
        }, title, "waystep-file-manager", p.width, p.height) catch null;
        if (p.surface) |s| s.setMinSize(p.width, p.height);
    }

    pub fn destroy(p: *Panel) void {
        const app = p.app;
        if (p.surface) |s| if (app.disp.alive(s)) s.destroy();
        p.surface = null;
        for (app.panels.items, 0..) |x, i| if (x == p) {
            _ = app.panels.orderedRemove(i);
            break;
        };
        switch (p.data) {
            .alert => |*a| {
                gpa.free(a.title);
                gpa.free(a.message);
                for (a.buttons.items) |b| gpa.free(b);
                a.buttons.deinit(gpa);
                for (a.then_paths.items) |x| gpa.free(x);
                a.then_paths.deinit(gpa);
            },
            .info => |*i| {
                if (i.measure) |m| m.release();
                gpa.free(i.path);
                i.icon.release();
                i.arena.deinit();
            },
            .job => |j| j.job.destroy(),
        }
        p.ui.deinit();
        gpa.destroy(p);
        app.maybeQuit();
    }

    fn onClose(ctx: *anyopaque) void {
        const p: *Panel = @ptrCast(@alignCast(ctx));
        switch (p.data) {
            .job => |*j| {
                // Closing a job's panel stops the job; it ends on its own.
                j.dismissed = true;
                j.job.cancel();
                if (p.surface) |s| s.destroy();
                p.surface = null;
            },
            else => p.destroy(),
        }
    }

    fn closeSoon(p: *Panel) void {
        p.closing = true;
        if (p.surface) |s| p.app.disp.closeLater(s);
    }

    // ---- passes ----

    fn input(ctx: *anyopaque, ev: display.Input) void {
        const p: *Panel = @ptrCast(@alignCast(ctx));
        const u = &p.ui;
        const e: ui.Event = switch (ev) {
            .motion => |m| blk: {
                u.pointer = .{ .x = m.x, .y = m.y };
                break :blk .motion;
            },
            .press => |m| blk: {
                u.pointer = .{ .x = m.x, .y = m.y };
                break :blk .{ .press = .{ .button = m.button, .time = m.time } };
            },
            .release => |m| blk: {
                u.pointer = .{ .x = m.x, .y = m.y };
                break :blk .{ .release = m.button };
            },
            .scroll => |m| .{ .scroll = m.steps },
            .key => |k| blk: {
                if (p.key(k.sym)) return;
                break :blk .{ .key = .{ .key = .fromKeysym(k.sym, k.utf8), .mods = k.mods } };
            },
            else => return,
        };
        u.begin(e, null);
        p.build() catch |err| std.log.err("handling input: {t}", .{err});
        u.end();
        if (u.changed or e != .motion) {
            u.changed = false;
            if (p.surface) |s| s.redraw();
        }
    }

    fn paint(ctx: *anyopaque, paint_: *ui.Paint) void {
        const p: *Panel = @ptrCast(@alignCast(ctx));
        p.width = @intCast(paint_.width);
        p.height = @intCast(paint_.height);
        paint_.canvas().fill(.{ .w = p.width, .h = p.height }, pal.gray);
        p.ui.begin(.none, paint_.surface());
        p.build() catch |err| std.log.err("drawing a panel: {t}", .{err});
        p.ui.end();
        if (p.ui.overlay(paint_.surface())) |r| paint_.flush(r);
    }

    /// Return chooses the default button, Escape the cancelling one.
    fn key(p: *Panel, sym: u32) bool {
        const enter = sym == c.XKB_KEY_Return or sym == c.XKB_KEY_KP_Enter;
        const escape = sym == c.XKB_KEY_Escape;
        if (!enter and !escape) return false;
        switch (p.data) {
            .alert => |*a| p.chooseAlert(if (enter) a.buttons.items.len - 1 else 0),
            .info => if (escape or enter) p.closeSoon(),
            .job => |*j| {
                if (escape) j.job.cancel() else if (j.job.phase == .asking) j.job.reply(.replace, j.for_all);
            },
        }
        return true;
    }

    fn build(p: *Panel) !void {
        if (p.closing) return;
        switch (p.data) {
            .alert => p.buildAlert(),
            .info => try p.buildInfo(),
            .job => p.buildJob(),
        }
    }

    // ---- alerts ----

    fn chooseAlert(p: *Panel, i: usize) void {
        const a = &p.data.alert;
        if (a.then_kind) |k| if (i == a.buttons.items.len - 1) {
            var list: std.ArrayList([]const u8) = .empty;
            defer list.deinit(gpa);
            for (a.then_paths.items) |x| list.append(gpa, x) catch {};
            p.app.startJob(k, list.items, null);
        };
        p.closeSoon();
    }

    fn alertIcon(p: *Panel) ?*raster.Image {
        return p.app.icons.get("dialog-warning", 96) orelse p.app.icons.get("system-file-manager", 96);
    }

    fn buildAlert(p: *Panel) void {
        const u = &p.ui;
        const a = &p.data.alert;
        const W = p.width;
        if (p.alertIcon()) |img| u.image(img, .{ .x = 16, .y = 14, .w = 48, .h = 48 });
        u.label(.{ .x = 76, .y = 22, .w = W - 92, .h = 32 }, a.title, .{ .font = p.app.style.big_font });
        // NeXT's alert panels rule off the title.
        if (u.painting()) {
            u.canvas().fill(.{ .x = 0, .y = 70, .w = W, .h = 1 }, pal.dark_gray);
            u.canvas().fill(.{ .x = 0, .y = 71, .w = W, .h = 1 }, pal.white);
        }
        const f = p.app.style.normal();
        const th = ui.textHeight(f, a.message, W - 32, true);
        u.label(.{ .x = 16, .y = 84, .w = W - 32, .h = th }, a.message, .{ .wrap = true });
        var x = W - 16;
        var i = a.buttons.items.len;
        while (i > 0) {
            i -= 1;
            const label = a.buttons.items[i];
            const bw = @max(80, ui.textWidth(f, label) + 24);
            x -= bw;
            if (u.button(Id.of("alert", i), .{ .x = x, .y = p.height - 40, .w = bw, .h = 26 }, label, .{})) p.chooseAlert(i);
            x -= 10;
        }
    }

    // ---- Get Info ----

    fn buildInfo(p: *Panel) !void {
        const u = &p.ui;
        const app = p.app;
        const in = &p.data.info;
        const W = p.width;
        const f = app.style.normal();
        const bf = app.style.bold();
        const fh: i32 = @intCast(f.height);
        u.image(in.icon, .{ .x = 16, .y = 14, .w = 48, .h = 48 });
        const name = std.fs.path.basename(in.path);
        u.label(.{ .x = 76, .y = 14, .w = W - 92, .h = 26 }, if (name.len == 0) "/" else name, .{ .font = app.style.big_font });
        u.label(.{ .x = 76, .y = 42, .w = W - 92, .h = fh + 2 }, p.kind(), .{ .color = pal.dark_gray });
        if (u.painting()) {
            u.canvas().fill(.{ .x = 0, .y = 72, .w = W, .h = 1 }, pal.dark_gray);
            u.canvas().fill(.{ .x = 0, .y = 73, .w = W, .h = 1 }, pal.white);
        }
        var y: i32 = 84;
        const lx = 16;
        const lw = 92;
        const vx = lx + lw + 8;
        const vw = W - vx - 16;
        const Row = struct {
            fn row(pp: *Panel, yy: *i32, label: []const u8, value: []const u8) void {
                const pu = &pp.ui;
                const fnt = pp.app.style.bold();
                const h: i32 = @as(i32, @intCast(fnt.height)) + 6;
                pu.label(.{ .x = lx, .y = yy.*, .w = lw, .h = h }, label, .{ .font = fnt, .alignment = .right });
                const vwid = pp.width - (lx + lw + 8) - 16;
                var buf: [256]u8 = undefined;
                pu.label(.{ .x = lx + lw + 8, .y = yy.*, .w = vwid, .h = h }, ui.fit(pp.app.style.normal(), value, vwid, &buf), .{});
                yy.* += h;
            }
        };
        _ = bf;
        _ = vw;
        var b1: [128]u8 = undefined;
        var b2: [128]u8 = undefined;
        const is_dir = (in.st.st_mode & c.S_IFMT) == c.S_IFDIR;
        const size: []const u8 = if (is_dir) blk: {
            const m = in.measure orelse break :blk "\u{2013}";
            if (!m.done.load(.acquire)) break :blk "Counting\u{2026}";
            var sb: [32]u8 = undefined;
            break :blk std.fmt.bufPrint(&b1, "{s} in {d} item{s}", .{ folder_mod.formatSize(&sb, m.bytes), m.files, if (m.files == 1) "" else "s" }) catch "";
        } else blk: {
            var sb: [32]u8 = undefined;
            const sz: u64 = @intCast(in.st.st_size);
            break :blk std.fmt.bufPrint(&b1, "{s} ({d} bytes)", .{ folder_mod.formatSize(&sb, sz), sz }) catch "";
        };
        Row.row(p, &y, "Size:", size);
        Row.row(p, &y, "Where:", std.fs.path.dirname(in.path) orelse "/");
        if (in.link_target) |t| Row.row(p, &y, "Link to:", t);
        Row.row(p, &y, "Modified:", folder_mod.formatDate(&b2, in.st.st_mtim.tv_sec));
        var b3: [128]u8 = undefined;
        Row.row(p, &y, "Changed:", folder_mod.formatDate(&b3, in.st.st_ctim.tv_sec));
        var b4: [128]u8 = undefined;
        Row.row(p, &y, "Opened:", folder_mod.formatDate(&b4, in.st.st_atim.tv_sec));
        var b5: [128]u8 = undefined;
        Row.row(p, &y, "Owner:", ownerText(&b5, in.lst.st_uid, in.lst.st_gid));
        if (in.free) |fr| {
            var b6: [128]u8 = undefined;
            var s1: [32]u8 = undefined;
            var s2: [32]u8 = undefined;
            Row.row(p, &y, "Volume:", std.fmt.bufPrint(&b6, "{s} free of {s}", .{ folder_mod.formatSize(&s1, fr[0]), folder_mod.formatSize(&s2, fr[1]) }) catch "");
        }
        // Permissions, as switches.
        y += 6;
        const box_h = 3 * (fh + 8) + fh + 20;
        u.frameBox(.{ .x = 12, .y = y, .w = W - 24, .h = box_h }, "Permissions");
        const who = [_][]const u8{ "Owner", "Group", "Others" };
        const what = [_][]const u8{ "Read", "Write", "Run" };
        const cw = @divTrunc(W - 24 - 90, 3);
        var changed = false;
        for (who, 0..) |wname, r| {
            const ry = y + fh + 8 + @as(i32, @intCast(r)) * (fh + 8);
            u.label(.{ .x = 22, .y = ry, .w = 70, .h = fh + 4 }, wname, .{});
            for (what, 0..) |label, k| {
                const i = r * 3 + k;
                const label2 = if (k == 2 and is_dir) "Enter" else label;
                if (u.checkBox(Id.of("perm", i), .{ .x = 96 + @as(i32, @intCast(k)) * cw, .y = ry, .w = cw - 4, .h = fh + 4 }, label2, &in.perms[i])) changed = true;
            }
        }
        if (changed) p.applyPerms();
        y += box_h + 10;
        if (in.app_names.len > 0) {
            u.label(.{ .x = lx, .y = y, .w = lw, .h = 24 }, "Opens with:", .{ .font = app.style.bold(), .alignment = .right });
            if (try u.popUp(Id.of("opens", 0), .{ .x = vx, .y = y, .w = W - vx - 16, .h = 24 }, &in.app_choice, .{ .items = in.app_names })) {
                app.apps.setDefault(in.mime, in.app_ids[in.app_choice]);
            }
            y += 32;
        }
        if (u.button(Id.of("open", 0), .{ .x = W - 96, .y = p.height - 40, .w = 80, .h = 26 }, "Open", .{})) {
            app.openPath(in.path);
        }
    }

    fn kind(p: *Panel) []const u8 {
        const in = &p.data.info;
        if ((in.lst.st_mode & c.S_IFMT) == c.S_IFLNK) return if ((in.st.st_mode & c.S_IFMT) == c.S_IFDIR) "Link to a folder" else "Link";
        if ((in.st.st_mode & c.S_IFMT) == c.S_IFDIR) return if (in.free != null) "Volume" else "Folder";
        return p.app.db.comment(p.app.io, in.mime) orelse in.mime;
    }

    fn applyPerms(p: *Panel) void {
        const in = &p.data.info;
        var mode: u32 = @intCast(in.st.st_mode & 0o7000);
        const bits = [_]u32{ 0o400, 0o200, 0o100, 0o040, 0o020, 0o010, 0o004, 0o002, 0o001 };
        for (bits, in.perms) |b, on| if (on) {
            mode |= b;
        };
        if (c.chmod(in.path.ptr, @intCast(mode)) != 0) {
            var mb: [400]u8 = undefined;
            p.app.alert("Cannot Change Permissions", std.fmt.bufPrint(&mb, "The permissions of \u{201c}{s}\u{201d} cannot be changed: {s}.", .{ std.fs.path.basename(in.path), std.mem.span(c.strerror(std.c._errno().*)) }) catch "The permissions cannot be changed.");
        }
        _ = c.stat(in.path.ptr, &in.st);
        readPerms(in);
    }

    // ---- jobs ----

    fn buildJob(p: *Panel) void {
        const u = &p.ui;
        const app = p.app;
        const jp = &p.data.job;
        const j = jp.job;
        const W = p.width;
        const f = app.style.normal();
        const fh: i32 = @intCast(f.height);
        j.lock();
        const phase = j.phase;
        const done_b = j.done_bytes;
        const total_b = j.total_bytes;
        const done_f = j.done_files;
        const total_f = j.total_files;
        var cur_buf: [256]u8 = undefined;
        const cur_len = @min(j.current_len, cur_buf.len);
        @memcpy(cur_buf[0..cur_len], j.current[0..cur_len]);
        var con_buf: [std.fs.max_path_bytes]u8 = undefined;
        const con_len = j.conflict_len;
        @memcpy(con_buf[0..con_len], j.conflict[0..con_len]);
        const con_dir = j.conflict_is_dir;
        j.unlock();
        const icon_name: []const u8 = switch (j.kind) {
            .trash => "user-trash-full",
            .delete, .empty_trash => "edit-delete",
            else => "system-file-manager",
        };
        if (app.icons.get(icon_name, 96) orelse app.icons.get("folder", 96)) |img| u.image(img, .{ .x = 16, .y = 14, .w = 48, .h = 48 });
        u.label(.{ .x = 76, .y = 14, .w = W - 92, .h = 26 }, j.title(), .{ .font = app.style.big_font });
        if (phase == .asking) {
            var mb: [600]u8 = undefined;
            const name = std.fs.path.basename(con_buf[0..con_len]);
            const where = std.fs.path.basename(std.fs.path.dirname(con_buf[0..con_len]) orelse "/");
            const msg = std.fmt.bufPrint(&mb, "A {s} named \u{201c}{s}\u{201d} is already in \u{201c}{s}\u{201d}. Replace it with the one being {s}?", .{
                if (con_dir) "folder" else "file", name, where,
                switch (j.kind) {
                    .move => "moved",
                    .restore => "restored",
                    else => "copied",
                },
            }) catch "";
            const th = ui.textHeight(f, msg, W - 92, true);
            u.label(.{ .x = 76, .y = 44, .w = W - 92, .h = th }, msg, .{ .wrap = true });
            _ = u.checkBox(Id.of("all", 0), .{ .x = 76, .y = p.height - 70, .w = 200, .h = fh + 4 }, "Do this for all", &jp.for_all);
            const choices = [_]struct { []const u8, ops.Answer }{ .{ "Stop", .stop }, .{ "Skip", .skip }, .{ "Keep Both", .keep_both }, .{ "Replace", .replace } };
            var x = W - 16;
            var i = choices.len;
            while (i > 0) {
                i -= 1;
                const bw = @max(76, ui.textWidth(f, choices[i][0]) + 20);
                x -= bw;
                if (u.button(Id.of("answer", i), .{ .x = x, .y = p.height - 40, .w = bw, .h = 26 }, choices[i][0], .{})) {
                    j.reply(choices[i][1], jp.for_all);
                    if (p.surface) |s| s.redraw();
                }
                x -= 8;
            }
            return;
        }
        var nb: [256]u8 = undefined;
        const what = if (phase == .counting) "Preparing\u{2026}" else ui.fit(f, cur_buf[0..cur_len], W - 92, &nb);
        u.label(.{ .x = 76, .y = 44, .w = W - 92, .h = fh + 4 }, what, .{});
        // The bar: bytes when the job moves data, else items.
        const by_bytes = total_b > 0;
        const frac: f64 = if (by_bytes)
            @as(f64, @floatFromInt(done_b)) / @as(f64, @floatFromInt(total_b))
        else if (total_f > 0) @as(f64, @floatFromInt(done_f)) / @as(f64, @floatFromInt(total_f)) else 0;
        const bar: Rect = .{ .x = 16, .y = 74, .w = W - 32, .h = 16 };
        if (u.painting()) {
            const cv = u.canvas();
            cv.fill(.{ .x = bar.x, .y = bar.y, .w = bar.w, .h = bar.h }, pal.white);
            const fw: i32 = @intFromFloat(@as(f64, @floatFromInt(bar.w - 4)) * std.math.clamp(frac, 0, 1));
            cv.gradient(.{ .x = bar.x + 2, .y = bar.y + 2, .w = fw, .h = bar.h - 4 }, pal.accent_top, pal.accent_bottom, .vertical);
            ui.look.well(cv, &pal, .{ .x = bar.x, .y = bar.y, .w = bar.w, .h = bar.h }, false);
        }
        var sb: [128]u8 = undefined;
        var s1: [32]u8 = undefined;
        var s2: [32]u8 = undefined;
        const status = if (phase == .counting)
            ""
        else if (by_bytes)
            std.fmt.bufPrint(&sb, "{s} of {s}", .{ folder_mod.formatSize(&s1, done_b), folder_mod.formatSize(&s2, total_b) }) catch ""
        else
            std.fmt.bufPrint(&sb, "{d} of {d} items", .{ done_f, total_f }) catch "";
        u.label(.{ .x = 16, .y = 96, .w = W - 140, .h = fh + 4 }, status, .{ .font = app.style.small_font, .color = pal.dark_gray });
        if (u.button(Id.of("stop", 0), .{ .x = W - 96, .y = p.height - 40, .w = 80, .h = 26 }, "Stop", .{})) j.cancel();
    }
};

// ---- making panels ----

/// An alert panel with `buttons`, the last being the default. With
/// `then`, choosing the last runs that job.
pub fn alert(app: *App, title: []const u8, message: []const u8, buttons: []const []const u8, then: ?Then) void {
    var a: Alert = .{
        .title = gpa.dupe(u8, title) catch return,
        .message = gpa.dupe(u8, message) catch return,
    };
    for (buttons) |b| a.buttons.append(gpa, gpa.dupe(u8, b) catch continue) catch {};
    if (then) |t| {
        a.then_kind = t.kind;
        for (t.paths) |x| a.then_paths.append(gpa, gpa.dupe(u8, x) catch continue) catch {};
    }
    const f = app.style.normal();
    const width: i32 = 420;
    const height = 84 + ui.textHeight(f, message, width - 32, true) + 62;
    const p = Panel.create(app, .{ .alert = a }, width, height) orelse return;
    p.show(title);
}

/// Asks before running a job that cannot be undone.
pub fn confirm(app: *App, title: []const u8, message: []const u8, button: []const u8, then: Then) void {
    alert(app, title, message, &.{ "Cancel", button }, then);
}

fn readPerms(in: *Info) void {
    const bits = [_]u32{ 0o400, 0o200, 0o100, 0o040, 0o020, 0o010, 0o004, 0o002, 0o001 };
    for (bits, 0..) |b, i| in.perms[i] = in.st.st_mode & b != 0;
}

fn ownerText(buf: []u8, uid: u32, gid: u32) []const u8 {
    var ub: [32]u8 = undefined;
    var gb: [32]u8 = undefined;
    const user: []const u8 = if (c.getpwuid(uid)) |pw| std.mem.span(pw.*.pw_name) else std.fmt.bufPrint(&ub, "{d}", .{uid}) catch "";
    const group: []const u8 = if (c.getgrgid(gid)) |gr| std.mem.span(gr.*.gr_name) else std.fmt.bufPrint(&gb, "{d}", .{gid}) catch "";
    return std.fmt.bufPrint(buf, "{s}, group {s}", .{ user, group }) catch "";
}

/// Get Info for the item at `path`: its window when one is open already.
pub fn info(app: *App, path_in: []const u8) void {
    for (app.panels.items) |p| if (p.data == .info and std.mem.eql(u8, p.data.info.path, path_in)) {
        if (p.surface) |s| app.disp.activate(s);
        return;
    };
    const path = gpa.dupeSentinel(u8, path_in, 0) catch return;
    var in: Info = .{
        .arena = .init(gpa),
        .path = path,
        .st = undefined,
        .lst = undefined,
        .mime = mime_mod.unknown,
        .icon = undefined,
    };
    if (c.lstat(path.ptr, &in.lst) != 0) {
        gpa.free(path);
        var mb: [600]u8 = undefined;
        app.alert("Cannot Get Info", std.fmt.bufPrint(&mb, "\u{201c}{s}\u{201d} cannot be read: {s}.", .{ path_in, std.mem.span(c.strerror(std.c._errno().*)) }) catch "The item cannot be read.");
        return;
    }
    if (c.stat(path.ptr, &in.st) != 0) in.st = in.lst;
    const a = in.arena.allocator();
    const is_dir = (in.st.st_mode & c.S_IFMT) == c.S_IFDIR;
    in.mime = if (is_dir) mime_mod.directory else app.typeOf(path);
    in.icon = (if (is_dir) app.folderIcon(path, 96) else app.icons.forMime(&app.db, in.mime, 96)).retain();
    readPerms(&in);
    if ((in.lst.st_mode & c.S_IFMT) == c.S_IFLNK) {
        var lb: [std.fs.max_path_bytes]u8 = undefined;
        const n = c.readlink(path.ptr, &lb, lb.len);
        if (n > 0) in.link_target = a.dupe(u8, lb[0..@intCast(n)]) catch null;
    }
    if (is_dir) {
        // A mount point: how full its volume is.
        var parent: c.struct_stat = undefined;
        var pb: [std.fs.max_path_bytes]u8 = undefined;
        const pz = std.fmt.bufPrintSentinel(&pb, "{s}/..", .{path}, 0) catch "";
        if (std.mem.eql(u8, path, "/") or (c.stat(pz.ptr, &parent) == 0 and parent.st_dev != in.st.st_dev)) {
            var vs: c.struct_statvfs = undefined;
            if (c.statvfs(path.ptr, &vs) == 0) in.free = .{ @as(u64, vs.f_bavail) * vs.f_frsize, @as(u64, vs.f_blocks) * vs.f_frsize };
        } else if (gpa.create(Measure)) |m| {
            m.* = .{ .path = gpa.dupeSentinel(u8, path, 0) catch {
                gpa.destroy(m);
                return;
            }, .wake_fd = app.wake_fd };
            if (std.Thread.spawn(.{}, Measure.run, .{m})) |t| {
                t.detach();
                in.measure = m;
            } else |_| {
                gpa.free(m.path);
                gpa.destroy(m);
            }
        } else |_| {}
    } else {
        const list = app.apps.forMime(&app.db, in.mime);
        defer gpa.free(list);
        var names: std.ArrayList([]const u8) = .empty;
        var ids: std.ArrayList([]const u8) = .empty;
        for (list) |ap| {
            names.append(a, a.dupe(u8, ap.name) catch continue) catch {};
            ids.append(a, a.dupe(u8, ap.id) catch continue) catch {};
        }
        in.app_names = names.items;
        in.app_ids = ids.items;
    }
    const fh: i32 = @intCast(app.style.normal().height);
    const rows: i32 = 6 + @as(i32, @intFromBool(in.link_target != null)) + @as(i32, @intFromBool(in.free != null));
    const height = 84 + rows * (fh + 6) + 6 + 3 * (fh + 8) + fh + 20 + 10 + (if (in.app_names.len > 0) @as(i32, 32) else 0) + 50;
    const p = Panel.create(app, .{ .info = in }, 400, height) orelse return;
    var tb: [300]u8 = undefined;
    const name = std.fs.path.basename(path);
    p.show(std.fmt.bufPrint(&tb, "{s} Info", .{if (name.len == 0) "/" else name}) catch "Info");
}

/// Shows a job's progress once it has run a moment.
pub fn addJob(app: *App, j: *ops.Job) void {
    _ = Panel.create(app, .{ .job = .{ .job = j, .started = ops.monotonicMs() } }, 400, 150);
}

/// Brings the panels up to date with their jobs and counts, shows jobs
/// that have run a moment or ask something, and ends finished ones.
/// Returns whether any job is still running.
pub fn update(app: *App) bool {
    var running = false;
    var i: usize = 0;
    while (i < app.panels.items.len) {
        const p = app.panels.items[i];
        switch (p.data) {
            .info => |in| if (in.measure != null) if (p.surface) |s| s.redraw(),
            .alert => {},
            .job => |*jp| {
                const j = jp.job;
                j.lock();
                const phase = j.phase;
                j.unlock();
                if (phase == .done) {
                    finish(app, p);
                    continue;
                }
                running = true;
                const due = ops.monotonicMs() - jp.started >= job_delay_ms or phase == .asking;
                if (due and !jp.dismissed) p.show(j.title());
                if (p.surface) |s| s.redraw();
            },
        }
        i += 1;
    }
    return running;
}

/// A job ended: its errors are shown, its results selected.
fn finish(app: *App, p: *Panel) void {
    const j = p.data.job.job;
    if (j.errors.items.len > 0) {
        var msg: std.ArrayList(u8) = .empty;
        defer msg.deinit(gpa);
        for (j.errors.items[0..@min(j.errors.items.len, 6)], 0..) |e, n| {
            if (n > 0) msg.append(gpa, '\n') catch {};
            msg.appendSlice(gpa, e) catch {};
        }
        if (j.errors.items.len > 6) msg.print(gpa, "\nand {d} more.", .{j.errors.items.len - 6}) catch {};
        var tb: [64]u8 = undefined;
        alert(app, std.fmt.bufPrint(&tb, "{s} Failed", .{j.title()}) catch "Failed", msg.items, &.{"OK"}, null);
    }
    app.jobFinished(j);
    p.destroy();
}
