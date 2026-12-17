//! Icons from the user's icon theme, found by the toolkit's icon_theme
//! (the theme, the themes it inherits, breeze and Adwaita for the file
//! types it lacks, then hicolor), loaded and cached. SVG icons are drawn
//! at the size asked for with librsvg, others scaled.

const std = @import("std");
const c = @import("c");
const toolkit = @import("toolkit");
const raster = toolkit.raster;
const icon_theme = toolkit.icon_theme;
const mime_mod = @import("mime.zig");

const gpa = std.heap.c_allocator;

pub const Icons = struct {
    lookup: icon_theme.Lookup,
    arena: std.heap.ArenaAllocator,
    /// Loaded icons by "name@size"; null for one that is not there.
    cache: std.StringHashMapUnmanaged(?*raster.Image) = .empty,

    pub fn init(io: std.Io, env: *const std.process.Environ.Map, home: []const u8) Icons {
        const theme = icon_theme.userTheme(gpa, io, env, home) catch null;
        defer if (theme) |t| gpa.free(t);
        // Fallbacks that draw most file types when the theme lacks them.
        const fallbacks = [_][]const u8{ "breeze", "Adwaita", "AdwaitaLegacy" };
        return .{ .lookup = .init(gpa, io, env, home, theme orelse "Adwaita", &fallbacks), .arena = .init(gpa) };
    }

    pub fn deinit(ic: *Icons) void {
        var it = ic.cache.valueIterator();
        while (it.next()) |v| if (v.*) |img| img.release();
        ic.lookup.deinit();
        ic.arena.deinit();
    }

    /// Icon `name`, or the picture at `name` when it is an absolute path,
    /// at `px` device pixels square, cached; null when no theme has it.
    /// The image belongs to the cache.
    pub fn get(ic: *Icons, name: []const u8, px: u32) ?*raster.Image {
        var kbuf: [std.fs.max_path_bytes + 16]u8 = undefined;
        const key = std.fmt.bufPrint(&kbuf, "{s}@{d}", .{ name, px }) catch return null;
        if (ic.cache.get(key)) |v| return v;
        var pbuf: [std.fs.max_path_bytes]u8 = undefined;
        const img: ?*raster.Image = if (std.fs.path.isAbsolute(name))
            loadFile(name, px)
        else if (ic.lookup.find(name, px, &pbuf)) |path| loadFile(path, px) else null;
        const k = ic.arena.allocator().dupe(u8, key) catch return img;
        ic.cache.put(ic.arena.allocator(), k, img) catch {};
        return img;
    }

    /// The first of `names` the themes have.
    pub fn first(ic: *Icons, names: []const ?[]const u8, px: u32) ?*raster.Image {
        for (names) |n| if (n) |name| if (ic.get(name, px)) |img| return img;
        return null;
    }

    /// The icon for a file of type `mime`, always something.
    pub fn forMime(ic: *Icons, db: *const mime_mod.Db, mime: []const u8, px: u32) *raster.Image {
        var buf: [3][128]u8 = undefined;
        const names = db.iconNames(mime, &buf);
        if (ic.first(&names, px)) |img| return img;
        if (std.mem.eql(u8, mime, mime_mod.directory)) if (ic.get("folder", px)) |img| return img;
        return ic.first(&.{ "unknown", "text-x-generic", "application-x-generic" }, px) orelse ic.placeholder(px);
    }

    /// A plain page, for a system without icon themes.
    fn placeholder(ic: *Icons, px: u32) *raster.Image {
        var kbuf: [64]u8 = undefined;
        const key = std.fmt.bufPrint(&kbuf, "\x00page@{d}", .{px}) catch unreachable;
        if (ic.cache.get(key)) |v| if (v) |img| return img;
        const img = raster.Image.create(gpa, px, px, true) catch @panic("out of memory");
        const m = px / 6;
        var y: u32 = m / 2;
        while (y < px - m / 2) : (y += 1) {
            var x: u32 = m;
            while (x < px - m) : (x += 1) {
                const edge = x == m or x == px - m - 1 or y == m / 2 or y == px - m / 2 - 1;
                const v: u8 = if (edge) 0x40 else 0xf0;
                raster.putPixel(img, @intCast(x), @intCast(y), .{ .red = v, .green = v, .blue = v, .alpha = 255 });
            }
        }
        const k = ic.arena.allocator().dupe(u8, key) catch return img;
        ic.cache.put(ic.arena.allocator(), k, img) catch {};
        return img;
    }
};

/// An RGBA image from malloc'd straight-alpha pixels, which it frees.
pub fn fromRgba(data: [*]u8, w: u32, h: u32) ?*raster.Image {
    defer c.free(data);
    const img = raster.Image.create(gpa, w, h, true) catch return null;
    @memcpy(img.pixels(), data[0 .. @as(usize, w) * h * 4]);
    return img;
}

/// The icon file at `path` drawn `px` pixels square: an SVG drawn at that
/// size, other images scaled to fit and centred.
pub fn loadFile(path: []const u8, px: u32) ?*raster.Image {
    const z = gpa.dupeSentinel(u8, path, 0) catch return null;
    defer gpa.free(z);
    if (std.mem.endsWith(u8, path, ".svg") or std.mem.endsWith(u8, path, ".svgz")) {
        const data = c.fm_svg_render_file(z.ptr, @intCast(px), @intCast(px)) orelse return null;
        return fromRgba(data, px, px);
    }
    const src = raster.loadImage(gpa, z, .{}) catch return null;
    defer src.release();
    return fit(src, px);
}

/// `src` scaled to w x h. raster's scaler drops the alpha channel, so
/// images with one are scaled here: averaged over the source pixels each
/// covers when shrinking, interpolated when growing, with premultiplied
/// alpha so transparent pixels' colours do not bleed into the edges.
pub fn scale(src: *raster.Image, w: u32, h: u32) ?*raster.Image {
    if (src.channels() != 4) return raster.smoothScaleImage(src, w, h, .mitchell) catch null;
    const out = raster.Image.create(gpa, w, h, true) catch return null;
    const sw = src.width;
    const sh = src.height;
    const sp = src.pixels();
    const dp = out.pixels();
    for (0..h) |y| for (0..w) |x| {
        var acc = [4]f32{ 0, 0, 0, 0 };
        var weight: f32 = 0;
        if (w <= sw and h <= sh) {
            const x0 = x * sw / w;
            const x1 = @max(x0 + 1, (x + 1) * sw / w);
            const y0 = y * sh / h;
            const y1 = @max(y0 + 1, (y + 1) * sh / h);
            for (y0..y1) |sy| for (x0..x1) |sx| {
                addPixel(&acc, sp, (sy * sw + sx) * 4, 1);
                weight += 1;
            };
        } else {
            // Bilinear, on pixel centres.
            const fx = std.math.clamp((@as(f32, @floatFromInt(x)) + 0.5) * @as(f32, @floatFromInt(sw)) / @as(f32, @floatFromInt(w)) - 0.5, 0, @as(f32, @floatFromInt(sw - 1)));
            const fy = std.math.clamp((@as(f32, @floatFromInt(y)) + 0.5) * @as(f32, @floatFromInt(sh)) / @as(f32, @floatFromInt(h)) - 0.5, 0, @as(f32, @floatFromInt(sh - 1)));
            const ix: usize = @intFromFloat(fx);
            const iy: usize = @intFromFloat(fy);
            const tx = fx - @as(f32, @floatFromInt(ix));
            const ty = fy - @as(f32, @floatFromInt(iy));
            const ix1 = @min(ix + 1, sw - 1);
            const iy1 = @min(iy + 1, sh - 1);
            addPixel(&acc, sp, (iy * sw + ix) * 4, (1 - tx) * (1 - ty));
            addPixel(&acc, sp, (iy * sw + ix1) * 4, tx * (1 - ty));
            addPixel(&acc, sp, (iy1 * sw + ix) * 4, (1 - tx) * ty);
            addPixel(&acc, sp, (iy1 * sw + ix1) * 4, tx * ty);
            weight = 1;
        }
        const d = (y * w + x) * 4;
        const a = acc[3] / weight;
        // acc[k] sums colour times alpha in 0 to 1; acc[3] alpha in 0 to 255.
        for (0..3) |k| dp[d + k] = if (acc[3] > 0) @intFromFloat(@round(std.math.clamp(acc[k] * 255 / acc[3] * 255, 0, 255))) else 0;
        dp[d + 3] = @intFromFloat(@round(std.math.clamp(a, 0, 255)));
    };
    return out;
}

/// Adds a pixel to `acc` with its colour premultiplied by its alpha (0
/// to 1) and its alpha in 0 to 255.
fn addPixel(acc: *[4]f32, px: []const u8, o: usize, k: f32) void {
    const a = @as(f32, @floatFromInt(px[o + 3])) / 255;
    for (0..3) |i| acc[i] += @as(f32, @floatFromInt(px[o + i])) / 255 * a * k;
    acc[3] += @as(f32, @floatFromInt(px[o + 3])) * k;
}

/// `src` scaled to fit `px` square, centred on transparency.
pub fn fit(src: *raster.Image, px: u32) ?*raster.Image {
    const k = @min(@as(f32, @floatFromInt(px)) / @as(f32, @floatFromInt(src.width)), @as(f32, @floatFromInt(px)) / @as(f32, @floatFromInt(src.height)));
    const w: u32 = @max(1, @as(u32, @intFromFloat(@round(@as(f32, @floatFromInt(src.width)) * k))));
    const h: u32 = @max(1, @as(u32, @intFromFloat(@round(@as(f32, @floatFromInt(src.height)) * k))));
    const scaled = if (w == src.width and h == src.height) src.retain() else scale(src, w, h) orelse return null;
    defer scaled.release();
    const out = raster.Image.create(gpa, px, px, true) catch return null;
    const ox = (px - w) / 2;
    const oy = (px - h) / 2;
    const sc = scaled.channels();
    const sp = scaled.pixels();
    const dp = out.pixels();
    for (0..h) |y| for (0..w) |x| {
        const s = (y * w + x) * sc;
        const d = ((y + oy) * px + x + ox) * 4;
        dp[d] = sp[s];
        dp[d + 1] = sp[s + 1];
        dp[d + 2] = sp[s + 2];
        dp[d + 3] = if (sc == 4) sp[s + 3] else 255;
    };
    return out;
}




pub fn iniValue(data: []const u8, group: []const u8, key: []const u8) ?[]const u8 {
    var in_group = false;
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#' or line[0] == ';') continue;
        if (line[0] == '[') {
            in_group = std.mem.eql(u8, std.mem.trim(u8, line, "[]"), group);
            continue;
        }
        if (!in_group) continue;
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        if (std.mem.eql(u8, std.mem.trim(u8, line[0..eq], " "), key)) return std.mem.trim(u8, line[eq + 1 ..], " \"");
    }
    return null;
}

/// `data` with `key` in `group` set to `value`, or removed when `value`
/// is null, keeping every other line; the group is added when missing.
pub fn withIniValue(a: std.mem.Allocator, data: []const u8, group: []const u8, key: []const u8, value: ?[]const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var in_group = false;
    var seen_group = false;
    var done = value == null;
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, data, "\n"), '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len > 0 and line[0] == '[') {
            if (in_group and !done) {
                try out.print(a, "{s}={s}\n", .{ key, value.? });
                done = true;
            }
            in_group = std.mem.eql(u8, std.mem.trim(u8, line, "[]"), group);
            seen_group = seen_group or in_group;
        } else if (in_group) if (std.mem.indexOfScalar(u8, line, '=')) |eq| {
            if (std.mem.eql(u8, std.mem.trim(u8, line[0..eq], " "), key)) {
                if (value) |v| try out.print(a, "{s}={s}\n", .{ key, v });
                done = true;
                continue;
            }
        };
        if (raw.len > 0 or out.items.len > 0) try out.print(a, "{s}\n", .{raw});
    }
    if (!done) {
        if (!seen_group) try out.print(a, "{s}[{s}]\n", .{ if (out.items.len > 0) "\n" else "", group });
        try out.print(a, "{s}={s}\n", .{ key, value.? });
    }
    return out.toOwnedSlice(a);
}

test "ini values" {
    try std.testing.expectEqualStrings("breeze", iniValue("[Settings]\ngtk-theme-name=x\ngtk-icon-theme-name = breeze\n", "Settings", "gtk-icon-theme-name").?);
    try std.testing.expect(iniValue("[Other]\nTheme=x\n", "Icons", "Theme") == null);
}

test "ini values set and removed" {
    const a = std.testing.allocator;
    // Dolphin's view settings stay; only [Desktop Entry]'s Icon changes.
    const dolphin = "[Dolphin]\nIcon=not-this\nViewMode=1\n\n[Desktop Entry]\nIcon=folder-red\nComment=x\n";
    const set = try withIniValue(a, dolphin, "Desktop Entry", "Icon", "/p/a.png");
    defer a.free(set);
    try std.testing.expectEqualStrings("[Dolphin]\nIcon=not-this\nViewMode=1\n\n[Desktop Entry]\nIcon=/p/a.png\nComment=x\n", set);
    const removed = try withIniValue(a, dolphin, "Desktop Entry", "Icon", null);
    defer a.free(removed);
    try std.testing.expectEqualStrings("[Dolphin]\nIcon=not-this\nViewMode=1\n\n[Desktop Entry]\nComment=x\n", removed);
    // The group added after the others, or the key at its end.
    const added = try withIniValue(a, "[Dolphin]\nViewMode=1\n", "Desktop Entry", "Icon", "folder-blue");
    defer a.free(added);
    try std.testing.expectEqualStrings("[Dolphin]\nViewMode=1\n\n[Desktop Entry]\nIcon=folder-blue\n", added);
    const appended = try withIniValue(a, "[Desktop Entry]\nComment=x\n[Dolphin]\nViewMode=1\n", "Desktop Entry", "Icon", "f");
    defer a.free(appended);
    try std.testing.expectEqualStrings("[Desktop Entry]\nComment=x\nIcon=f\n[Dolphin]\nViewMode=1\n", appended);
    const fresh = try withIniValue(a, "", "Desktop Entry", "Icon", "f");
    defer a.free(fresh);
    try std.testing.expectEqualStrings("[Desktop Entry]\nIcon=f\n", fresh);
}

test "scaling keeps transparency" {
    // 4x4: a red opaque top-left 2x2, the rest transparent black.
    const src = try raster.Image.create(gpa, 4, 4, true);
    defer src.release();
    const p = src.pixels();
    @memset(p, 0);
    for ([_]usize{ 0, 1, 4, 5 }) |i| @memcpy(p[i * 4 ..][0..4], &[4]u8{ 255, 0, 0, 255 });
    const half = scale(src, 2, 2).?;
    defer half.release();
    const h = half.pixels();
    // The red quarter stays opaque red, the rest transparent.
    try std.testing.expectEqualSlices(u8, &.{ 255, 0, 0, 255 }, h[0..4]);
    try std.testing.expectEqual(@as(u8, 0), h[4 + 3]);
    try std.testing.expectEqual(@as(u8, 0), h[12 + 3]);
    // Shrunk to one pixel: a quarter covered, its colour still pure red
    // (not darkened by the transparent black around it).
    const one = scale(src, 1, 1).?;
    defer one.release();
    const o = one.pixels();
    try std.testing.expectEqualSlices(u8, &.{ 255, 0, 0 }, o[0..3]);
    try std.testing.expect(o[3] >= 63 and o[3] <= 64);
    // Grown, the far corner stays transparent.
    const big = scale(src, 8, 8).?;
    defer big.release();
    try std.testing.expectEqual(@as(u8, 0), big.pixels()[(8 * 8 - 1) * 4 + 3]);
    try std.testing.expectEqual(@as(u8, 255), big.pixels()[3]);
}
