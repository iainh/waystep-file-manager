//! The file manager's panels, drawn with WINGs widgets the way NeXT's
//! panels look: alert panels with the icon, a bold title and the buttons
//! at the bottom right; Get Info (Tracker's info window: kind, size,
//! where, dates, permissions and the application that opens it); and the
//! progress panel of a copy, move or deletion, which asks what to do when
//! a name is taken; the panel asking for an encrypted volume's
//! passphrase; and Tracker's Select panel, which selects items by name.
//!
//! A job's panel shows only when the job takes more than a moment, so
//! quick copies do not flash a window.

const std = @import("std");
const c = @import("c");
const toolkit = @import("toolkit");
const ui = toolkit.ui;
const pal = &@import("style.zig").palette;
const raster = toolkit.raster;
const display = toolkit.client;
const Id = ui.Id;
const Ui = ui.Context;
const Rect = ui.Rect;
const Layout = ui.Layout;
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
    /// Where a folder's icon is, which takes a picture dropped on it as
    /// the folder's icon, and whether a drag is over it.
    icon_rect: Rect = .{},
    drop_over: bool = false,
};

const Job = struct {
    job: *ops.Job,
    started: i64,
    /// The panel was closed: the job was stopped, and it is not shown again.
    dismissed: bool = false,
    for_all: bool = false,
};

/// Asking for an encrypted volume's passphrase, to unlock it.
const Unlock = struct {
    /// The encrypted block and the volume's name, both owned.
    object: [:0]u8,
    name: []u8,
    field: ui.TextField,
    /// UDisks is unlocking it: the field and Unlock wait.
    busy: bool = false,
    /// Why the last try failed, in `status_buf`.
    status: []const u8 = "",
    status_buf: [600]u8 = undefined,
};

/// Tracker's Select panel: selects the items of a folder's window whose
/// names match.
const Select = struct {
    /// The folder whose window it selects in, owned.
    path: []u8,
    field: ui.TextField,
    /// A `folder_mod.Match`, as the pop-up keeps it.
    how: usize = 0,
    fold: bool = true,
    invert: bool = false,
};

const match_labels = [_][]const u8{ "starts with", "ends with", "contains", "matches wildcard" };

pub const Data = union(enum) { alert: Alert, info: Info, job: Job, unlock: Unlock, select: Select };

pub const Panel = struct {
    app: *App,
    surface: ?*display.Surface = null,
    ui: Ui,
    data: Data,
    width: i32,
    height: i32,
    closing: bool = false,
    /// The pass only works out how tall the panel wants to be.
    measuring: bool = false,

    /// A panel `width` wide, as tall as its contents want.
    fn create(app: *App, data: Data, width: i32) ?*Panel {
        const p = gpa.create(Panel) catch return null;
        p.* = .{
            .app = app,
            .ui = Ui.init(gpa, app.style.lib, app.style.config) catch {
                gpa.destroy(p);
                return null;
            },
            .data = data,
            .width = width,
            .height = 0,
        };
        p.ui.theme.palette = pal.*;
        app.panels.append(gpa, p) catch {
            p.ui.deinit();
            gpa.destroy(p);
            return null;
        };
        p.fitHeight();
        return p;
    }

    /// Makes the panel as tall as its contents want at its width, as a
    /// GTK dialog takes its natural size.
    fn fitHeight(p: *Panel) void {
        p.measuring = true;
        defer p.measuring = false;
        p.ui.begin(.none, null);
        p.build() catch |err| std.log.err("measuring a panel: {t}", .{err});
        p.ui.end();
    }

    /// While measuring: notes the layout's height, and tells the pass to
    /// stop before it lays anything out.
    fn measured(p: *Panel, l: *Layout) bool {
        if (!p.measuring) return false;
        p.height = l.preferredHeight();
        return true;
    }

    fn show(p: *Panel, title: []const u8) void {
        if (p.surface != null) return;
        p.surface = p.app.disp.window(.{
            .ctx = p,
            .paint = paint,
            .overlay = overlay,
            .ui = &p.ui,
            .input = input,
            .close = onClose,
            .dnd = onDnd,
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
            .unlock => |*k| {
                std.crypto.secureZero(u8, k.field.text.items);
                k.field.deinit(gpa);
                gpa.free(k.object);
                gpa.free(k.name);
            },
            .select => |*s| {
                s.field.deinit(gpa);
                gpa.free(s.path);
            },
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
        if (ev == .key and p.key(ev.key.sym)) return;
        const e = display.uiEvent(u, ev) orelse return;
        u.begin(e, null);
        p.build() catch |err| std.log.err("handling input: {t}", .{err});
        u.end();
        if (p.surface) |s| s.redrawAfter(u, e) else {
            u.changed = false;
        }
    }

    fn paint(ctx: *anyopaque, paint_: *ui.Paint) ?ui.Rect {
        const p: *Panel = @ptrCast(@alignCast(ctx));
        p.width = @intCast(paint_.width);
        p.height = @intCast(paint_.height);
        paint_.canvas().fill(.{ .w = p.width, .h = p.height }, pal.gray);
        p.ui.begin(.none, paint_.surface());
        p.build() catch |err| std.log.err("drawing a panel: {t}", .{err});
        p.ui.end();
        return null;
    }

    fn overlay(ctx: *anyopaque, paint_: *ui.Paint) ?ui.Rect {
        const p: *Panel = @ptrCast(@alignCast(ctx));
        return p.ui.overlay(paint_.surface());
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
            .unlock => if (enter) p.submitUnlock() else p.closeSoon(),
            .select => if (enter) p.submitSelect() else p.closeSoon(),
        }
        return true;
    }

    fn build(p: *Panel) !void {
        if (p.closing) return;
        switch (p.data) {
            .alert => try p.buildAlert(),
            .info => try p.buildInfo(),
            .job => try p.buildJob(),
            .unlock => try p.buildUnlock(),
            .select => try p.buildSelect(),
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

    /// The heading of an alert or Get Info: an icon beside a title and a
    /// line under it, ruled off from the rest as NeXT's panels are.
    const Heading = struct { icon: Layout.Handle, title: Layout.Handle, sub: ?Layout.Handle, rule: Layout.Handle };

    fn heading(l: *Layout, title: []const u8, sub: ?[]const u8) !Heading {
        const row = try l.row(l.root, .{ .inset = .{ .px = 14 }, .spacing = .{ .px = 12 } });
        const icon = try l.leaf(row, .fixed(48), .fixed(48), .{ .@"align" = .start });
        const text = try l.column(row, .{ .expand = true, .spacing = .none, .@"align" = .center });
        const t = try l.label(text, title, .title, .{});
        const s = if (sub) |x| try l.label(text, x, .normal, .{}) else null;
        return .{ .icon = icon, .title = t, .sub = s, .rule = try l.leaf(l.root, .{}, .fixed(2), .{}) };
    }

    fn paintRule(u: *Ui, r: Rect) void {
        u.fill(.{ .x = r.x, .y = r.y, .w = r.w, .h = 1 }, pal.dark_gray);
        u.fill(.{ .x = r.x, .y = r.y + 1, .w = r.w, .h = 1 }, pal.white);
    }

    /// The row of buttons along a panel's foot, at its right.
    fn buttonRow(l: *Layout) !Layout.Handle {
        const row = try l.row(l.root, .{ .inset = .{ .px = 14 }, .spacing = .{ .px = 10 } });
        _ = try l.glue(row);
        return row;
    }

    /// The button Return presses, with a ring around it.
    fn defaultButton(u: *Ui, id: Id, r: Rect, label: []const u8, enabled: bool) bool {
        const clicked = u.button(id, r, label, .{ .enabled = enabled });
        if (u.painting()) ui.look.button(u.canvas(), &u.theme, r, .{ .enabled = enabled, .pressed = u.pushed(id, r), .default = true }, label);
        return clicked;
    }

    fn alertIcon(p: *Panel) ?*raster.Image {
        return p.app.icons.get("dialog-warning", 96) orelse p.app.icons.get("system-file-manager", 96);
    }

    fn buildAlert(p: *Panel) !void {
        const u = &p.ui;
        const a = &p.data.alert;
        var l = try u.layout(.{ .w = p.width, .h = p.height }, .{ .spacing = .none });
        const head = try heading(&l, a.title, null);
        const body = try l.column(l.root, .{ .expand = true, .inset = .{ .px = 16 } });
        const message = try l.wrapLabel(body, a.message, .normal, .{});
        const foot = try buttonRow(&l);
        var buttons: [8]Layout.Handle = undefined;
        const n = @min(a.buttons.items.len, buttons.len);
        for (a.buttons.items[0..n], 0..) |label, i| buttons[i] = try l.button(foot, label, .{ .min_width = 80 });
        if (p.measured(&l)) return;
        l.solve();

        if (p.alertIcon()) |img| u.image(img, l.rect(head.icon));
        u.label(l.rect(head.title), a.title, .{ .font = u.theme.title });
        paintRule(u, l.rect(head.rule));
        u.label(l.rect(message), a.message, .{ .wrap = true });
        for (a.buttons.items[0..n], 0..) |label, i| {
            const id = Id.of("alert", i);
            const at = l.rect(buttons[i]);
            if (if (i + 1 == n) defaultButton(u, id, at, label, true) else u.button(id, at, label, .{})) p.chooseAlert(i);
        }
    }

    // ---- unlocking ----

    const passphrase_id = Id.of("passphrase", 0);

    fn buildUnlock(p: *Panel) !void {
        const u = &p.ui;
        const k = &p.data.unlock;
        k.field.setFont(u.theme.fonts.normal);
        var tb: [300]u8 = undefined;
        const title = std.fmt.bufPrint(&tb, "Unlock \u{201c}{s}\u{201d}", .{k.name}) catch "Unlock";
        var mb: [400]u8 = undefined;
        const message = std.fmt.bufPrint(&mb, "\u{201c}{s}\u{201d} is encrypted. Type its passphrase to unlock it.", .{k.name}) catch "";
        var l = try u.layout(.{ .w = p.width, .h = p.height }, .{ .spacing = .none });
        const head = try heading(&l, title, null);
        const body = try l.column(l.root, .{ .expand = true, .inset = .{ .px = 16 } });
        const text = try l.wrapLabel(body, message, .normal, .{});
        const line = try l.row(body, .{});
        const prompt = try l.label(line, "Passphrase:", .normal, .{ .@"align" = .center });
        const field = try l.field(line, .{ .expand = true, .@"align" = .center });
        // Two lines, so a failure fits without the panel growing.
        const status = try l.leaf(body, .{}, .fixed(2 * u.theme.metrics.line_height), .{});
        const foot = try buttonRow(&l);
        const cancel = try l.button(foot, "Cancel", .{ .min_width = 80 });
        const ok = try l.button(foot, "Unlock", .{ .min_width = 80 });
        if (p.measured(&l)) return;
        l.solve();

        if (p.app.icons.get("dialog-password", 96) orelse p.alertIcon()) |img| u.image(img, l.rect(head.icon));
        u.label(l.rect(head.title), title, .{ .font = u.theme.title });
        paintRule(u, l.rect(head.rule));
        u.label(l.rect(text), message, .{ .wrap = true });
        u.label(l.rect(prompt), "Passphrase:", .{ .color = if (k.busy) pal.disabled else null });
        if (k.busy) {
            u.focus = null;
            if (u.painting()) {
                const r = l.rect(field);
                u.fill(r, pal.gray);
                u.canvas().outline(r, pal.shade);
            }
        } else {
            // The field has the keyboard while it takes the passphrase.
            u.focus = passphrase_id;
            if (try u.textField(passphrase_id, &k.field, l.rect(field), .{}) == .submitted) p.submitUnlock();
        }
        const shown = if (k.busy) "Unlocking\u{2026}" else k.status;
        const red: ui.Color = .{ .r = 0xb0, .g = 0x10, .b = 0x10 };
        u.label(l.rect(status), shown, .{ .wrap = true, .color = if (k.busy) null else red });
        if (u.button(Id.of("unlock-cancel", 0), l.rect(cancel), "Cancel", .{})) p.closeSoon();
        if (defaultButton(u, Id.of("unlock-ok", 0), l.rect(ok), "Unlock", !k.busy and k.field.text.items.len > 0)) p.submitUnlock();
    }

    // ---- selecting by name ----

    const pattern_id = Id.of("pattern", 0);

    fn buildSelect(p: *Panel) !void {
        const u = &p.ui;
        const s = &p.data.select;
        s.field.setFont(u.theme.fonts.normal);
        var l = try u.layout(.{ .w = p.width, .h = p.height }, .{ .spacing = .none });
        const body = try l.column(l.root, .{ .expand = true, .inset = .{ .px = 14 } });
        const line = try l.row(body, .{});
        const name = try l.label(line, "Name", .normal, .{ .@"align" = .center });
        const how = try l.popUp(line, &match_labels, .{ .@"align" = .center });
        const field = try l.field(line, .{ .expand = true, .@"align" = .center });
        const switches = try l.row(body, .{ .spacing = .{ .px = 16 } });
        const fold = try l.checkBox(switches, "Ignore case", .{});
        const invert = try l.checkBox(switches, "Invert", .{});
        const foot = try buttonRow(&l);
        const cancel = try l.button(foot, "Cancel", .{ .min_width = 80 });
        const ok = try l.button(foot, "Select", .{ .min_width = 80 });
        if (p.measured(&l)) return;
        l.solve();

        u.label(l.rect(name), "Name", .{});
        _ = try u.popUp(Id.of("how", 0), l.rect(how), &s.how, .{ .items = &match_labels });
        // The field keeps the keyboard, so typing goes straight into it.
        u.focus = pattern_id;
        if (try u.textField(pattern_id, &s.field, l.rect(field), .{}) == .submitted) p.submitSelect();
        _ = u.checkBox(Id.of("fold", 0), l.rect(fold), "Ignore case", &s.fold);
        _ = u.checkBox(Id.of("invert", 0), l.rect(invert), "Invert", &s.invert);
        if (u.button(Id.of("select-cancel", 0), l.rect(cancel), "Cancel", .{})) p.closeSoon();
        if (defaultButton(u, Id.of("select-ok", 0), l.rect(ok), "Select", s.field.text.items.len > 0)) p.submitSelect();
    }

    /// Selects in the folder's window, if it is still open, and closes.
    fn submitSelect(p: *Panel) void {
        const s = &p.data.select;
        if (s.field.text.items.len == 0) return;
        if (p.app.windowFor(s.path)) |w| {
            w.selectMatching(@fromBackingInt(@intCast(s.how)), s.field.text.items, s.fold, s.invert);
            p.app.disp.activate(w.surface);
        }
        p.closeSoon();
    }

    /// Hands the passphrase to UDisks, and wipes it from the field.
    fn submitUnlock(p: *Panel) void {
        const k = &p.data.unlock;
        if (k.busy or k.field.text.items.len == 0) return;
        k.status = "";
        k.busy = p.app.udisks.unlock(k.object, k.field.text.items, k.name, p);
        if (!k.busy) k.status = "The disk service, UDisks, cannot be reached.";
        std.crypto.secureZero(u8, k.field.text.items);
        k.field.setText(gpa, "") catch {};
        if (p.surface) |s| s.redraw();
    }

    // ---- Get Info ----

    fn buildInfo(p: *Panel) !void {
        const u = &p.ui;
        const app = p.app;
        const in = &p.data.info;
        const bold = u.theme.fonts.bold;
        const name = std.fs.path.basename(in.path);
        var l = try u.layout(.{ .w = p.width, .h = p.height }, .{ .spacing = .none });
        const head = try heading(&l, if (name.len == 0) "/" else name, p.kind());
        const body = try l.column(l.root, .{ .expand = true, .inset = .{ .px = 16 }, .spacing = .{ .px = 10 } });

        // The facts, a bold label before each.
        var b1: [128]u8 = undefined;
        var b2: [128]u8 = undefined;
        var b3: [128]u8 = undefined;
        var b4: [128]u8 = undefined;
        var b5: [128]u8 = undefined;
        var b6: [128]u8 = undefined;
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
        const Fact = struct { label: []const u8, value: []const u8 };
        var facts: [9]Fact = undefined;
        var nf: usize = 0;
        facts[nf] = .{ .label = "Size:", .value = size };
        nf += 1;
        facts[nf] = .{ .label = "Where:", .value = std.fs.path.dirname(in.path) orelse "/" };
        nf += 1;
        if (in.link_target) |t| {
            facts[nf] = .{ .label = "Link to:", .value = t };
            nf += 1;
        }
        for ([_]struct { []const u8, i64 }{
            .{ "Modified:", in.st.st_mtim.tv_sec },
            .{ "Changed:", in.st.st_ctim.tv_sec },
            .{ "Opened:", in.st.st_atim.tv_sec },
        }, [_]*[128]u8{ &b2, &b3, &b4 }) |d, buf| {
            facts[nf] = .{ .label = d[0], .value = folder_mod.formatDate(buf, d[1]) };
            nf += 1;
        }
        facts[nf] = .{ .label = "Owner:", .value = ownerText(&b5, in.lst.st_uid, in.lst.st_gid) };
        nf += 1;
        if (in.free) |fr| {
            var s1: [32]u8 = undefined;
            var s2: [32]u8 = undefined;
            facts[nf] = .{ .label = "Volume:", .value = std.fmt.bufPrint(&b6, "{s} free of {s}", .{ folder_mod.formatSize(&s1, fr[0]), folder_mod.formatSize(&s2, fr[1]) }) catch "" };
            nf += 1;
        }
        // The labels' column, as wide here as under the permissions.
        var label_w = u.labelWidth(bold, "Opens with:");
        for (facts[0..nf]) |f| label_w = @max(label_w, u.labelWidth(bold, f.label));
        const line_h = u.theme.metrics.line_height;
        const grid = try l.grid(body, 2, .{ .spacing = .{ .px = 2 } });
        var fact_cells: [9][2]Layout.Handle = undefined;
        for (facts[0..nf], 0..) |f, i| {
            fact_cells[i][0] = try l.label(grid, f.label, .bold, .{ .min_width = label_w });
            fact_cells[i][1] = try l.leaf(grid, .{}, .fixed(line_h), .{ .expand = true });
        }

        // Permissions, as switches.
        const who = [_][]const u8{ "Owner", "Group", "Others" };
        const what = [_][]const u8{ "Read", "Write", if (is_dir) "Enter" else "Run" };
        const perms = try l.group(body, .{});
        const perm_form = try l.form(perms, .{ .spacing = .none });
        var perm_rows: [3]Layout.FormRow = undefined;
        var perm_boxes: [9]Layout.Handle = undefined;
        for (who, 0..) |wname, r| {
            perm_rows[r] = try l.formRow(perm_form, wname);
            const switches = try l.row(perm_rows[r].row, .{ .homogeneous = true });
            for (what, 0..) |label, k| perm_boxes[r * 3 + k] = try l.checkBox(switches, label, .{});
        }

        // What opens it.
        var opens: ?[2]Layout.Handle = null;
        if (in.app_names.len > 0) {
            const g = try l.grid(body, 2, .{ .spacing = .{ .px = 8 } });
            opens = .{
                try l.label(g, "Opens with:", .bold, .{ .min_width = label_w }),
                try l.popUp(g, in.app_names, .{ .expand = true }),
            };
        }
        const foot = try buttonRow(&l);
        const custom = is_dir and app.customIcon(in.path) != null;
        const revert = if (custom) try l.button(foot, "Revert Icon", .{ .min_width = 80 }) else null;
        const open = try l.button(foot, "Open", .{ .min_width = 80 });
        if (p.measured(&l)) return;
        l.solve();

        in.icon_rect = l.rect(head.icon);
        u.image(if (in.drop_over) app.shaded(in.icon, true) else in.icon, in.icon_rect);
        u.label(l.rect(head.title), if (name.len == 0) "/" else name, .{ .font = u.theme.title });
        u.label(l.rect(head.sub.?), p.kind(), .{ .color = pal.dark_gray });
        paintRule(u, l.rect(head.rule));
        for (facts[0..nf], fact_cells[0..nf]) |f, cells| {
            u.label(l.rect(cells[0]), f.label, .{ .font = bold, .alignment = .right });
            const r = l.rect(cells[1]);
            var buf: [256]u8 = undefined;
            u.label(r, ui.fit(u.theme.fonts.normal, f.value, r.w - 8, &buf), .{});
        }
        u.frameBox(l.rect(perms), "Permissions");
        var changed = false;
        for (who, 0..) |wname, r| {
            u.label(l.rect(perm_rows[r].label), wname, .{});
            for (what, 0..) |label, k| {
                const i = r * 3 + k;
                if (u.checkBox(Id.of("perm", i), l.rect(perm_boxes[i]), label, &in.perms[i])) changed = true;
            }
        }
        if (changed) p.applyPerms();
        if (opens) |o| {
            u.label(l.rect(o[0]), "Opens with:", .{ .font = bold, .alignment = .right });
            if (try u.popUp(Id.of("opens", 0), l.rect(o[1]), &in.app_choice, .{ .items = in.app_names })) {
                app.apps.setDefault(in.mime, in.app_ids[in.app_choice]);
            }
        }
        if (revert) |r| if (u.button(Id.of("revert", 0), l.rect(r), "Revert Icon", .{})) p.setFolderIcon(null);
        if (u.button(Id.of("open", 0), l.rect(open), "Open", .{})) app.openPath(in.path);
    }

    /// A folder's Get Info takes a picture dropped on its icon as the
    /// folder's icon.
    fn onDnd(ctx: *anyopaque, ev: display.Dnd) display.DndReply {
        const p: *Panel = @ptrCast(@alignCast(ctx));
        if (p.data != .info or (p.data.info.st.st_mode & c.S_IFMT) != c.S_IFDIR) return .none;
        const in = &p.data.info;
        const at: ?[2]i32 = switch (ev) {
            .enter => |e| .{ e.x, e.y },
            .motion => |e| .{ e.x, e.y },
            .drop => |d| .{ d.x, d.y },
            .leave => null,
        };
        const over = if (at) |pt| in.icon_rect.contains(.{ .x = pt[0], .y = pt[1] }) else false;
        const was = in.drop_over;
        in.drop_over = over and ev != .drop;
        if (in.drop_over != was) if (p.surface) |s| s.redraw();
        if (!over) return .none;
        if (ev != .drop) return .link;
        var parsed: std.ArrayList([:0]u8) = .empty;
        defer {
            for (parsed.items) |x| gpa.free(x);
            parsed.deinit(gpa);
        }
        const pic: [:0]const u8 = if (p.app.drag) |d| (if (d.paths.items.len > 0) d.paths.items[0] else return .none) else blk: {
            parsed = ops.parseUriList(ev.drop.uris orelse return .none);
            break :blk if (parsed.items.len > 0) parsed.items[0] else return .none;
        };
        if (!std.mem.startsWith(u8, p.app.typeOf(pic), "image/")) {
            var mb: [600]u8 = undefined;
            p.app.alert("Not a Picture", std.fmt.bufPrint(&mb, "\u{201c}{s}\u{201d} is not a picture, so it cannot be the folder\u{2019}s icon.", .{std.fs.path.basename(pic)}) catch "Only a picture can be a folder\u{2019}s icon.");
            return .none;
        }
        p.setFolderIcon(pic);
        return ev.drop.action;
    }

    fn setFolderIcon(p: *Panel, icon: ?[]const u8) void {
        const in = &p.data.info;
        p.app.setFolderIcon(in.path, icon);
        in.icon.release();
        in.icon = p.app.folderIcon(in.path, 96).retain();
        if (p.surface) |s| s.redraw();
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

    fn buildJob(p: *Panel) !void {
        const u = &p.ui;
        const app = p.app;
        const jp = &p.data.job;
        const j = jp.job;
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

        // The icon beside the title and what is happening, or the
        // question being asked; the bar and its count below.
        var l = try u.layout(.{ .w = p.width, .h = p.height }, .{ .inset = .{ .px = 14 }, .spacing = .{ .px = 8 } });
        const head = try l.row(l.root, .{ .spacing = .{ .px = 12 } });
        const icon = try l.leaf(head, .fixed(48), .fixed(48), .{ .@"align" = .start });
        const asking = phase == .asking;
        const text = try l.column(head, .{ .expand = true, .spacing = if (asking) .{ .px = 6 } else .none });
        const title = try l.label(text, j.title(), .title, .{});
        var mb: [600]u8 = undefined;
        const msg: []const u8 = if (asking) blk: {
            const name = std.fs.path.basename(con_buf[0..con_len]);
            const where = std.fs.path.basename(std.fs.path.dirname(con_buf[0..con_len]) orelse "/");
            break :blk std.fmt.bufPrint(&mb, "A {s} named \u{201c}{s}\u{201d} is already in \u{201c}{s}\u{201d}. Replace it with the one being {s}?", .{
                if (con_dir) "folder" else "file", name, where,
                switch (j.kind) {
                    .move => "moved",
                    .restore => "restored",
                    else => "copied",
                },
            }) catch "";
        } else "";
        const detail = if (asking) try l.wrapLabel(text, msg, .normal, .{}) else try l.leaf(text, .{}, .fixed(u.theme.metrics.row_height), .{});
        const for_all = if (asking) try l.checkBox(text, "Do this for all", .{}) else null;
        const bar = if (asking) null else try l.leaf(l.root, .{}, .fixed(16), .{});
        const count = if (asking) null else try l.label(l.root, "", .small, .{});
        _ = try l.glue(l.root);
        const foot = try l.row(l.root, .{ .spacing = .{ .px = 8 } });
        _ = try l.glue(foot);
        const choices = [_]struct { []const u8, ops.Answer }{ .{ "Stop", .stop }, .{ "Skip", .skip }, .{ "Keep Both", .keep_both }, .{ "Replace", .replace } };
        var answers: [choices.len]Layout.Handle = undefined;
        if (asking) {
            for (choices, 0..) |ch, i| answers[i] = try l.button(foot, ch[0], .{ .min_width = 76 });
        }
        const stop = if (asking) null else try l.button(foot, "Stop", .{ .min_width = 80 });
        if (p.measured(&l)) return;
        l.solve();

        if (app.icons.get(icon_name, 96) orelse app.icons.get("folder", 96)) |img| u.image(img, l.rect(icon));
        u.label(l.rect(title), j.title(), .{ .font = u.theme.title });
        if (asking) {
            u.label(l.rect(detail), msg, .{ .wrap = true });
            // Under the question, whose text starts 4 pixels into its label.
            var all_r = l.rect(for_all.?);
            all_r.x += 4;
            _ = u.checkBox(Id.of("all", 0), all_r, "Do this for all", &jp.for_all);
            for (choices, 0..) |ch, i| {
                const id = Id.of("answer", i);
                const at = l.rect(answers[i]);
                if (if (ch[1] == .replace) defaultButton(u, id, at, ch[0], true) else u.button(id, at, ch[0], .{})) {
                    j.reply(ch[1], jp.for_all);
                    if (p.surface) |s| s.redraw();
                }
            }
            return;
        }
        const dr = l.rect(detail);
        var nb: [256]u8 = undefined;
        const what = if (phase == .counting) "Preparing\u{2026}" else ui.fit(u.theme.fonts.normal, cur_buf[0..cur_len], dr.w - 8, &nb);
        u.label(dr, what, .{});
        // The bar: bytes when the job moves data, else items.
        const by_bytes = total_b > 0;
        const frac: f64 = if (by_bytes)
            @as(f64, @floatFromInt(done_b)) / @as(f64, @floatFromInt(total_b))
        else if (total_f > 0) @as(f64, @floatFromInt(done_f)) / @as(f64, @floatFromInt(total_f)) else 0;
        if (u.painting()) {
            const cv = u.canvas();
            const br = l.rect(bar.?);
            const corners: ui.look.Corners = .save(cv, br.x, br.y, br.w, br.h);
            cv.fill(br, pal.white);
            const fw: i32 = @intFromFloat(@as(f64, @floatFromInt(br.w - 4)) * std.math.clamp(frac, 0, 1));
            cv.gradient(.{ .x = br.x + 2, .y = br.y + 2, .w = fw, .h = br.h - 4 }, pal.accent_top, pal.accent_bottom, .vertical);
            ui.look.well(cv, pal, br, false);
            corners.round(cv, pal.outline);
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
        u.label(l.rect(count.?), status, .{ .font = u.theme.small, .color = pal.dark_gray });
        if (u.button(Id.of("stop", 0), l.rect(stop.?), "Stop", .{})) j.cancel();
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
    const p = Panel.create(app, .{ .alert = a }, 420) orelse return;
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
    const p = Panel.create(app, .{ .info = in }, 400) orelse return;
    var tb: [300]u8 = undefined;
    const name = std.fs.path.basename(path);
    p.show(std.fmt.bufPrint(&tb, "{s} Info", .{if (name.len == 0) "/" else name}) catch "Info");
}

/// The Select panel for the window of the folder at `path`.
pub fn select(app: *App, path: []const u8) void {
    for (app.panels.items) |p| if (p.data == .select and std.mem.eql(u8, p.data.select.path, path)) {
        if (p.surface) |s| app.disp.activate(s);
        return;
    };
    const s: Select = .{
        .path = gpa.dupe(u8, path) catch return,
        .field = ui.TextField.init(app.style.theme.fonts.normal, .{}),
    };
    const p = Panel.create(app, .{ .select = s }, 420) orelse return;
    var tb: [300]u8 = undefined;
    const name = std.fs.path.basename(path);
    p.show(std.fmt.bufPrint(&tb, "Select in {s}", .{if (name.len == 0) "/" else name}) catch "Select");
}

/// Asks for the passphrase of the encrypted volume `object`, called
/// `name`, and unlocks it with UDisks.
pub fn unlock(app: *App, object: []const u8, name: []const u8) void {
    for (app.panels.items) |p| if (p.data == .unlock and std.mem.eql(u8, p.data.unlock.object, object)) {
        if (p.surface) |s| app.disp.activate(s);
        return;
    };
    var k: Unlock = .{
        .object = gpa.dupeSentinel(u8, object, 0) catch return,
        .name = gpa.dupe(u8, name) catch return,
        .field = ui.TextField.init(app.style.theme.fonts.normal, .{}),
    };
    k.field.secure = true;
    const p = Panel.create(app, .{ .unlock = k }, 420) orelse return;
    p.show("Unlock Volume");
}

/// How unlocking from panel `panel` went: it closes once the volume is
/// unlocked, else says why it was not (nothing, when the person dismissed
/// polkit's prompt). False when the panel has gone.
pub fn unlockDone(app: *App, panel: *anyopaque, err: ?[]const u8) bool {
    for (app.panels.items) |p| {
        if (@as(*anyopaque, p) != panel or p.data != .unlock) continue;
        const k = &p.data.unlock;
        k.busy = false;
        if (err) |e| {
            const n = @min(e.len, k.status_buf.len);
            @memcpy(k.status_buf[0..n], e[0..n]);
            k.status = k.status_buf[0..n];
            if (p.surface) |s| s.redraw();
        } else p.closeSoon();
        return true;
    }
    return false;
}

/// Shows a job's progress once it has run a moment.
pub fn addJob(app: *App, j: *ops.Job) void {
    _ = Panel.create(app, .{ .job = .{ .job = j, .started = ops.monotonicMs() } }, 400);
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
            .alert, .unlock, .select => {},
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
