//! Pop-up menus drawn as WayStep draws its own: the theme's title and
//! entry textures, colours and fonts, a black border, submenus cascading
//! to the right with their first entry level with the entry that opened
//! them, shortcuts on the right. Each menu is an xdg popup that grabs the
//! pointer, so a click anywhere else closes them all.
//!
//! An entry whose `nav` names a folder opens a submenu of that folder's
//! contents, built when it opens, each folder in it cascading again: the
//! navigation menus of BeOS's Tracker.
//!
//! The compositor gives the keyboard to the window under the menus, so the
//! application passes keys on with `key`.

const std = @import("std");
const c = @import("c");
const toolkit = @import("toolkit");
const ui = toolkit.ui;
const pal = &@import("style.zig").palette;
const raster = toolkit.raster;
const display = toolkit.client;
const Style = @import("style.zig").Style;

const gpa = std.heap.c_allocator;

pub const Item = struct {
    label: []const u8,
    /// The shortcut, shown on the right.
    key: ?[]const u8 = null,
    cmd: u32 = 0,
    arg: ?[]const u8 = null,
    enabled: bool = true,
    /// A check mark: on, off, or none for an entry that is not a switch.
    check: ?bool = null,
    sub: ?[]const Item = null,
    /// A folder whose contents become the submenu.
    nav: ?[]const u8 = null,
    icon: ?*raster.Image = null,
};

/// Where a chosen entry's command goes.
pub const Target = struct {
    ctx: *anyopaque,
    run: *const fn (ctx: *anyopaque, cmd: u32, arg: ?[]const u8) void,
};

/// Builds a folder's navigation entries in `arena`.
pub const NavFn = *const fn (ctx: *anyopaque, arena: std.mem.Allocator, path: []const u8) []const Item;

const indicator_space = 14;
const icon_px = 16;

const Win = struct {
    menus: *Menus,
    surface: *display.Surface,
    title: ?[]const u8,
    items: []const Item,
    level: usize,
    width: i32,
    title_h: i32,
    entry_h: i32,
    has_check: bool,
    has_icon: bool,
    highlighted: ?usize = null,
    /// The entry whose submenu is open.
    open_sub: ?usize = null,

    fn itemAt(w: *const Win, x: i32, y: i32) ?usize {
        if (x < 0 or x >= w.width or y < w.title_h) return null;
        const i: usize = @intCast(@divTrunc(y - w.title_h, w.entry_h));
        return if (i < w.items.len) i else null;
    }

    fn itemY(w: *const Win, i: usize) i32 {
        return w.title_h + @as(i32, @intCast(i)) * w.entry_h;
    }
};

pub const Menus = struct {
    style: *Style,
    disp: *display.Display,
    /// Owns every open menu's entries and text.
    arena: std.heap.ArenaAllocator,
    stack: std.ArrayList(*Win) = .empty,
    target: ?Target = null,
    nav: ?struct { ctx: *anyopaque, f: NavFn } = null,
    /// The pointer moved onto an entry since the menus opened, so a release
    /// chooses: the press that opened them may still be held.
    armed: bool = false,

    pub fn init(style: *Style, disp: *display.Display) Menus {
        return .{ .style = style, .disp = disp, .arena = .init(gpa) };
    }

    pub fn isOpen(m: *const Menus) bool {
        return m.stack.items.len > 0;
    }

    /// An allocator for entries that live while the menus are open.
    pub fn alloc(m: *Menus) std.mem.Allocator {
        return m.arena.allocator();
    }

    /// Opens a menu at (x, y) on `parent`, closing any open one.
    pub fn open(m: *Menus, parent: *display.Surface, x: i32, y: i32, title: ?[]const u8, items: []const Item, target: Target) void {
        // The entries may live in the arena: close without freeing it.
        m.closeWindows(0);
        m.target = target;
        m.armed = false;
        _ = m.openAt(parent, .{ .anchor = .{ x, y, 1, 1 } }, title, items, 0);
    }

    fn openAt(m: *Menus, parent: *display.Surface, place: display.Display.Placement, title: ?[]const u8, items: []const Item, level: usize) ?*Win {
        if (items.len == 0) return null;
        const s = m.style;
        const ef = s.menu_font;
        const tf = s.menu_title_font;
        var w = gpa.create(Win) catch return null;
        w.* = .{
            .menus = m,
            .surface = undefined,
            .title = title,
            .items = items,
            .level = level,
            .width = 0,
            .title_h = if (title != null) @as(i32, @intCast(tf.height)) + 8 else 0,
            .entry_h = @as(i32, @intCast(ef.height)) + 6,
            .has_check = false,
            .has_icon = false,
        };
        var lw: i32 = 0;
        var rw: i32 = 4;
        for (items) |it| {
            if (it.check != null) w.has_check = true;
            if (it.icon != null) w.has_icon = true;
            lw = @max(lw, ui.textWidth(ef, it.label) + 10);
            if (it.key) |k| rw = @max(rw, ui.textWidth(ef, k) + 14) else if (it.sub != null or it.nav != null) rw = @max(rw, 16);
        }
        if (w.has_check) lw += indicator_space;
        if (w.has_icon) lw += icon_px + 4;
        w.width = @max(lw + rw, if (title) |t| ui.textWidth(tf, t) + 20 else 0);
        w.width = @max(w.width, 80);
        const h = w.title_h + @as(i32, @intCast(items.len)) * w.entry_h;
        // Room for the border.
        var p = place;
        if (place.beside) p.anchor[1] -= w.title_h + 1;
        w.surface = m.disp.popup(parent, .{
            .ctx = w,
            .paint = paint,
            .input = input,
            .close = onClose,
        }, w.width + 2, h + 2, p, true) catch {
            gpa.destroy(w);
            return null;
        };
        m.stack.append(gpa, w) catch {};
        return w;
    }

    /// Closes every menu.
    pub fn close(m: *Menus) void {
        m.closeWindows(0);
        _ = m.arena.reset(.retain_capacity);
        m.target = null;
    }

    /// Closes the menus from `level` up, the deepest first.
    fn closeWindows(m: *Menus, level: usize) void {
        while (m.stack.items.len > level) {
            const w = m.stack.pop().?;
            if (m.disp.alive(w.surface)) w.surface.destroy();
            gpa.destroy(w);
        }
        if (level > 0 and m.stack.items.len == level) {
            const top = m.stack.items[level - 1];
            top.open_sub = null;
            top.surface.redraw();
        }
    }

    fn openSub(m: *Menus, w: *Win, i: usize) void {
        if (w.open_sub == i) return;
        m.closeWindows(w.level + 1);
        const it = w.items[i];
        if (!it.enabled) return;
        const items: []const Item = if (it.sub) |sub| sub else if (it.nav) |path| blk: {
            const n = m.nav orelse return;
            break :blk n.f(n.ctx, m.alloc(), path);
        } else return;
        const empty = [_]Item{.{ .label = "(empty)", .enabled = false }};
        const shown: []const Item = if (items.len == 0) m.alloc().dupe(Item, &empty) catch return else items;
        if (m.openAt(w.surface, .{ .anchor = .{ 0, w.itemY(i) + 1, w.width + 1, w.entry_h }, .beside = true }, it.label, shown, w.level + 1) != null) {
            w.open_sub = i;
        }
    }

    fn choose(m: *Menus, w: *Win, i: usize) void {
        const it = w.items[i];
        if (!it.enabled) return;
        if (it.sub != null or (it.nav != null and it.cmd == 0)) return m.openSub(w, i);
        const t = m.target orelse return m.close();
        const arg: ?[]u8 = if (it.arg) |a| gpa.dupe(u8, a) catch null else null;
        defer if (arg) |a| gpa.free(a);
        const cmd = it.cmd;
        m.close();
        t.run(t.ctx, cmd, arg);
    }

    /// A key typed while the menus are open: true when they took it.
    pub fn key(m: *Menus, sym: u32) bool {
        if (m.stack.items.len == 0) return false;
        const w = m.stack.items[m.stack.items.len - 1];
        switch (sym) {
            c.XKB_KEY_Escape => m.close(),
            c.XKB_KEY_Down, c.XKB_KEY_Up => {
                const n = w.items.len;
                var i: usize = w.highlighted orelse (if (sym == c.XKB_KEY_Down) n - 1 else 0);
                for (0..n) |_| {
                    i = if (sym == c.XKB_KEY_Down) (i + 1) % n else (i + n - 1) % n;
                    if (w.items[i].enabled) break;
                }
                w.highlighted = i;
                w.surface.redraw();
            },
            c.XKB_KEY_Right => if (w.highlighted) |i| {
                m.openSub(w, i);
                if (m.stack.items.len > w.level + 1) {
                    const sub = m.stack.items[w.level + 1];
                    sub.highlighted = 0;
                }
            },
            c.XKB_KEY_Left => if (w.level > 0) m.closeWindows(w.level),
            c.XKB_KEY_Return, c.XKB_KEY_KP_Enter, c.XKB_KEY_space => if (w.highlighted) |i| m.choose(w, i),
            else => {},
        }
        return true;
    }

    // ---- surface handlers ----

    fn onClose(ctx: *anyopaque) void {
        const w: *Win = @ptrCast(@alignCast(ctx));
        w.menus.close();
    }

    fn input(ctx: *anyopaque, ev: display.Input) void {
        const w: *Win = @ptrCast(@alignCast(ctx));
        const m = w.menus;
        switch (ev) {
            .motion => |p| {
                const i = w.itemAt(p.x - 1, p.y - 1);
                if (i != null) m.armed = true;
                if (i == w.highlighted) return;
                w.highlighted = i;
                w.surface.redraw();
                if (i) |idx| {
                    const it = w.items[idx];
                    if (it.sub != null or it.nav != null) m.openSub(w, idx) else m.closeWindows(w.level + 1);
                }
            },
            .leave => {
                // Keep the entry whose submenu is open lit.
                if (w.open_sub == null and w.highlighted != null) {
                    w.highlighted = null;
                    w.surface.redraw();
                }
            },
            .press => |p| {
                m.armed = true;
                const i = w.itemAt(p.x - 1, p.y - 1) orelse return;
                const it = w.items[i];
                if (it.sub != null or (it.nav != null and it.cmd == 0)) m.openSub(w, i);
            },
            .release => |r| {
                if (!m.armed) return;
                const i = w.itemAt(r.x - 1, r.y - 1) orelse return;
                m.choose(w, i);
            },
            .key => |k| _ = m.key(k.sym),
            else => {},
        }
    }

    fn paint(ctx: *anyopaque, frame: *ui.Paint) ?ui.Rect {
        const w: *Win = @ptrCast(@alignCast(ctx));
        const s = w.menus.style;
        const t = &s.theme;
        const cv = frame.canvas();
        cv.fill(.{ .x = 0, .y = 0, .w = @as(i32, @intCast(frame.width)), .h = @as(i32, @intCast(frame.height)) }, pal.black);
        const x0: i32 = 1;
        var y: i32 = 1;
        if (w.title) |title| {
            if (s.menuTexture(@intCast(w.width), @intCast(w.title_h), true)) |img| frame.drawImage(cv, img, .{ .x = x0, .y = y, .w = w.width, .h = w.title_h });
            const fh: i32 = @intCast(s.menu_title_font.height);
            var buf: [256]u8 = undefined;
            const shown = fit(s.menu_title_font, title, w.width - 12, &buf);
            cv.text(s.menu_title_font, .{ .x = x0 + 6, .y = y + @divTrunc(w.title_h - fh, 2) }, Style.rgb(t.menu_title_color), shown);
            y += w.title_h;
        }
        const ef = s.menu_font;
        const fh: i32 = @intCast(ef.height);
        // One texture behind every entry, or one per entry, as MenuStyle
        // says.
        const entries_h = @as(i32, @intCast(w.items.len)) * w.entry_h;
        const tex = s.menuTexture(@intCast(w.width), @intCast(if (s.menu_one_texture) entries_h else w.entry_h), false);
        if (s.menu_one_texture) if (tex) |img| frame.drawImage(cv, img, .{ .x = x0, .y = y, .w = w.width, .h = entries_h });
        for (w.items, 0..) |it, i| {
            const ey = y + @as(i32, @intCast(i)) * w.entry_h;
            const lit = w.highlighted == i and it.enabled;
            if (lit and s.menu_one_texture) {
                if (s.highlightImage()) |img| frame.drawImage(cv, img, .{ .x = x0, .y = ey, .w = w.width, .h = w.entry_h });
            } else if (lit) {
                cv.fill(.{ .x = x0, .y = ey, .w = w.width, .h = w.entry_h }, Style.rgb(t.highlight_color));
            } else if (!s.menu_one_texture) if (tex) |img| frame.drawImage(cv, img, .{ .x = x0, .y = ey, .w = w.width, .h = w.entry_h });
            const col = if (!it.enabled) Style.rgb(t.menu_disabled_color) else if (lit) Style.rgb(t.highlight_text_color) else Style.rgb(t.menu_text_color);
            var tx = x0 + 5;
            if (w.has_check) {
                if (it.check == true) check(cv, tx, ey + @divTrunc(w.entry_h - 9, 2), col);
                tx += indicator_space;
            }
            if (w.has_icon) {
                if (it.icon) |img| frame.drawImage(cv, img, .{ .x = tx, .y = ey + @divTrunc(w.entry_h - icon_px, 2), .w = icon_px, .h = icon_px });
                tx += icon_px + 4;
            }
            const ty = ey + @divTrunc(w.entry_h - fh, 2);
            var buf: [256]u8 = undefined;
            cv.text(ef, .{ .x = tx, .y = ty }, col, fit(ef, it.label, w.width - (tx - x0) - 18, &buf));
            if (it.key) |k| {
                cv.text(ef, .{ .x = x0 + w.width - 6 - ui.textWidth(ef, k), .y = ty }, col, k);
            } else if (it.sub != null or it.nav != null) {
                // The cascade arrow.
                const ax: f32 = @floatFromInt(x0 + w.width - 12);
                const ay: f32 = @floatFromInt(ey + @divTrunc(w.entry_h, 2));
                cv.triangle(.{ .{ ax, ay - 4 }, .{ ax + 6, ay }, .{ ax, ay + 4 } }, col);
            }
        }
        return null;
    }
};

/// Window Maker's menu check mark (menu_check_indicator).
fn check(cv: ui.Canvas, x: i32, y: i32, col: ui.Color) void {
    const rows = [_]u16{ 0x100, 0x183, 0x0c3, 0x063, 0x033, 0x01b, 0x00f, 0x007, 0x003 };
    for (rows, 0..) |bits, r| for (0..9) |b| {
        if (bits & (@as(u16, 1) << @intCast(b)) != 0) cv.fill(.{ .x = x + @as(i32, @intCast(b)), .y = y + @as(i32, @intCast(r)), .w = 1, .h = 1 }, col);
    };
}

/// `s`, or as much of it as fits in `w` followed by an ellipsis.
pub fn fit(f: *toolkit.ui.Font, s: []const u8, w: i32, buf: *[256]u8) []const u8 {
    if (ui.textWidth(f, s) <= w) return s;
    var n = @min(s.len, buf.len - 3);
    while (n > 0) : (n -= 1) {
        if (n < s.len and s[n] & 0xc0 == 0x80) continue;
        @memcpy(buf[0..n], s[0..n]);
        @memcpy(buf[n..][0..3], "\u{2026}");
        if (ui.textWidth(f, buf[0 .. n + 3]) <= w) return buf[0 .. n + 3];
    }
    return "";
}
