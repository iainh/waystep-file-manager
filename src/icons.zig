//! Icons from the user's icon theme, found as the freedesktop icon theme
//! specification finds them: the theme, the themes it inherits, then
//! hicolor, each searched in ~/.local/share/icons, ~/.icons and every
//! $XDG_DATA_DIRS/icons, then /usr/share/pixmaps. Each theme's files are
//! listed once, on its first lookup, so later lookups are hash lookups.
//! SVG icons are drawn at the size asked for with librsvg, others scaled.

const std = @import("std");
const c = @import("c");
const toolkit = @import("toolkit");
const raster = toolkit.raster;
const mime_mod = @import("mime.zig");

const gpa = std.heap.c_allocator;

const Kind = enum { fixed, scalable, threshold };

const SubDir = struct {
    path: []const u8,
    size: u32,
    min: u32,
    max: u32,
    threshold: u32,
    scale: u32,
    kind: Kind,

    /// DirectorySizeDistance, in device pixels.
    fn distance(d: SubDir, px: u32) u32 {
        const s = d.size * d.scale;
        return switch (d.kind) {
            .fixed => if (s > px) s - px else px - s,
            .scalable => if (px < d.min * d.scale) d.min * d.scale - px else if (px > d.max * d.scale) px - d.max * d.scale else 0,
            .threshold => if (px + d.threshold * d.scale < s) s - d.threshold * d.scale - px else if (px > s + d.threshold * d.scale) px - s - d.threshold * d.scale else 0,
        };
    }
};

const Hit = struct { root: u16, dir: u16, ext: Ext };
const Ext = enum { svg, png, xpm };

const Theme = struct {
    name: []const u8,
    roots: std.ArrayList([]const u8) = .empty,
    dirs: std.ArrayList(SubDir) = .empty,
    inherits: std.ArrayList([]const u8) = .empty,
    /// Icon name to where it is, filled on the first lookup.
    index: ?std.StringHashMapUnmanaged(std.ArrayList(Hit)) = null,
};

pub const Icons = struct {
    arena: std.heap.ArenaAllocator,
    io: std.Io,
    /// The themes to search, in order, ending with hicolor.
    chain: std.ArrayList(*Theme) = .empty,
    pixmap_dirs: std.ArrayList([]const u8) = .empty,
    /// Loaded icons by "name@size"; null for one that is not there.
    cache: std.StringHashMapUnmanaged(?*raster.Image) = .empty,

    pub fn init(io: std.Io, env: *const std.process.Environ.Map, home: []const u8) Icons {
        var ic: Icons = .{ .arena = .init(gpa), .io = io };
        const a = ic.arena.allocator();
        var bases: std.ArrayList([]const u8) = .empty;
        if (env.get("XDG_DATA_HOME")) |d| if (d.len > 0) bases.append(a, std.fs.path.join(a, &.{ d, "icons" }) catch d) catch {};
        if (bases.items.len == 0) bases.append(a, std.fs.path.join(a, &.{ home, ".local/share/icons" }) catch "") catch {};
        bases.append(a, std.fs.path.join(a, &.{ home, ".icons" }) catch "") catch {};
        const dd = env.get("XDG_DATA_DIRS") orelse "";
        var it = std.mem.tokenizeScalar(u8, if (dd.len > 0) dd else "/usr/local/share:/usr/share", ':');
        while (it.next()) |d| {
            bases.append(a, std.fs.path.join(a, &.{ d, "icons" }) catch continue) catch {};
            ic.pixmap_dirs.append(a, std.fs.path.join(a, &.{ d, "pixmaps" }) catch continue) catch {};
        }
        const wanted = userTheme(a, io, env, home);
        ic.addTheme(bases.items, wanted, 0);
        // Fallbacks that draw most file types when the theme lacks them.
        for ([_][]const u8{ "breeze", "Adwaita", "AdwaitaLegacy", "hicolor" }) |n| ic.addTheme(bases.items, n, 0);
        return ic;
    }

    pub fn deinit(ic: *Icons) void {
        var it = ic.cache.valueIterator();
        while (it.next()) |v| if (v.*) |img| img.release();
        ic.arena.deinit();
    }

    fn addTheme(ic: *Icons, bases: []const []const u8, name: []const u8, depth: u32) void {
        if (depth > 6 or name.len == 0) return;
        for (ic.chain.items) |t| if (std.mem.eql(u8, t.name, name)) return;
        const a = ic.arena.allocator();
        const t = a.create(Theme) catch return;
        t.* = .{ .name = a.dupe(u8, name) catch return };
        var have_index = false;
        for (bases) |b| {
            const root = std.fs.path.join(a, &.{ b, name }) catch continue;
            if (!isDir(root)) continue;
            t.roots.append(a, root) catch continue;
            if (have_index) continue;
            const ip = std.fs.path.join(a, &.{ root, "index.theme" }) catch continue;
            const data = std.Io.Dir.cwd().readFileAlloc(ic.io, ip, a, .limited(1 << 20)) catch continue;
            parseIndex(a, t, data);
            have_index = true;
        }
        if (!have_index) return;
        ic.chain.append(a, t) catch return;
        // Inherited themes come right after; hicolor always last.
        for (t.inherits.items) |p| if (!std.mem.eql(u8, p, "hicolor")) ic.addTheme(bases, p, depth + 1);
    }

    /// The file of icon `name` at `px` device pixels, or null.
    pub fn find(ic: *Icons, name: []const u8, px: u32, buf: []u8) ?[]const u8 {
        for (ic.chain.items) |t| {
            const idx = ic.indexOf(t);
            const hits = idx.get(name) orelse continue;
            var best: ?Hit = null;
            var best_d: u32 = std.math.maxInt(u32);
            for (hits.items) |h| {
                const d = t.dirs.items[h.dir];
                var dist = d.distance(px);
                // Icons drawn for a bigger scale are drawn for a smaller
                // size: they look crude enlarged. Pixels come from the
                // size asked for, so unscaled directories come first.
                if (d.scale != 1) dist +|= 1000;
                // Equally far: a vector icon, then a bigger one.
                if (h.ext != .svg) dist = dist *| 2 +| 1;
                if (dist < best_d or (dist == best_d and best != null and d.size > t.dirs.items[best.?.dir].size)) {
                    best = h;
                    best_d = dist;
                }
            }
            const h = best orelse continue;
            return std.fmt.bufPrint(buf, "{s}/{s}/{s}.{t}", .{ t.roots.items[h.root], t.dirs.items[h.dir].path, name, h.ext }) catch null;
        }
        for (ic.pixmap_dirs.items) |d| for ([_][]const u8{ "svg", "png", "xpm" }) |ext| {
            const p = std.fmt.bufPrint(buf, "{s}/{s}.{s}", .{ d, name, ext }) catch continue;
            if (p.len < buf.len) {
                buf[p.len] = 0;
                if (c.access(@ptrCast(p.ptr), c.R_OK) == 0) return p;
            }
        };
        return null;
    }

    fn indexOf(ic: *Icons, t: *Theme) *std.StringHashMapUnmanaged(std.ArrayList(Hit)) {
        if (t.index) |*i| return i;
        const a = ic.arena.allocator();
        t.index = .empty;
        const idx = &t.index.?;
        for (t.roots.items, 0..) |root, ri| for (t.dirs.items, 0..) |sd, di| {
            var pbuf: [std.fs.max_path_bytes:0]u8 = undefined;
            const p = std.fmt.bufPrintSentinel(&pbuf, "{s}/{s}", .{ root, sd.path }, 0) catch continue;
            const dir = c.opendir(p.ptr) orelse continue;
            defer _ = c.closedir(dir);
            while (c.readdir(dir)) |de| {
                const fname = std.mem.span(@as([*:0]const u8, @ptrCast(&de.*.d_name)));
                const dot = std.mem.lastIndexOfScalar(u8, fname, '.') orelse continue;
                const ext = std.meta.stringToEnum(Ext, fname[dot + 1 ..]) orelse continue;
                const gop = idx.getOrPut(a, fname[0..dot]) catch continue;
                if (!gop.found_existing) {
                    gop.key_ptr.* = a.dupe(u8, fname[0..dot]) catch continue;
                    gop.value_ptr.* = .empty;
                }
                gop.value_ptr.append(a, .{ .root = @intCast(ri), .dir = @intCast(di), .ext = ext }) catch {};
            }
        };
        return idx;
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
        else if (ic.find(name, px, &pbuf)) |path| loadFile(path, px) else null;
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

fn isDir(path: []const u8) bool {
    var buf: [std.fs.max_path_bytes:0]u8 = undefined;
    const z = std.fmt.bufPrintSentinel(&buf, "{s}", .{path}, 0) catch return false;
    var st: c.struct_stat = undefined;
    return c.stat(z.ptr, &st) == 0 and (st.st_mode & c.S_IFMT) == c.S_IFDIR;
}

fn parseIndex(a: std.mem.Allocator, t: *Theme, data: []const u8) void {
    var dir_names: std.ArrayList([]const u8) = .empty;
    var group: []const u8 = "";
    // Values per group, read in one pass.
    const Info = struct { size: u32 = 0, min: u32 = 0, max: u32 = 0, threshold: u32 = 2, scale: u32 = 1, kind: Kind = .threshold };
    var infos: std.StringHashMapUnmanaged(Info) = .empty;
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        if (line[0] == '[') {
            group = std.mem.trim(u8, line, "[]");
            continue;
        }
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const k = std.mem.trim(u8, line[0..eq], " ");
        const v = std.mem.trim(u8, line[eq + 1 ..], " ");
        if (std.mem.eql(u8, group, "Icon Theme")) {
            if (std.mem.eql(u8, k, "Directories") or std.mem.eql(u8, k, "ScaledDirectories")) {
                var it = std.mem.tokenizeScalar(u8, v, ',');
                while (it.next()) |d| dir_names.append(a, a.dupe(u8, d) catch continue) catch {};
            } else if (std.mem.eql(u8, k, "Inherits")) {
                var it = std.mem.tokenizeScalar(u8, v, ',');
                while (it.next()) |d| t.inherits.append(a, a.dupe(u8, std.mem.trim(u8, d, " ")) catch continue) catch {};
            }
            continue;
        }
        const gop = infos.getOrPut(a, group) catch continue;
        if (!gop.found_existing) {
            gop.key_ptr.* = a.dupe(u8, group) catch continue;
            gop.value_ptr.* = .{};
        }
        const n = std.fmt.parseInt(u32, v, 10) catch 0;
        const info = gop.value_ptr;
        if (std.mem.eql(u8, k, "Size")) info.size = n else if (std.mem.eql(u8, k, "MinSize")) info.min = n else if (std.mem.eql(u8, k, "MaxSize")) info.max = n else if (std.mem.eql(u8, k, "Threshold")) info.threshold = n else if (std.mem.eql(u8, k, "Scale")) info.scale = @max(1, n) else if (std.mem.eql(u8, k, "Type")) {
            info.kind = if (std.ascii.eqlIgnoreCase(v, "Fixed")) .fixed else if (std.ascii.eqlIgnoreCase(v, "Scalable")) .scalable else .threshold;
        }
    }
    for (dir_names.items) |d| {
        const info = infos.get(d) orelse continue;
        if (info.size == 0) continue;
        t.dirs.append(a, .{
            .path = d,
            .size = info.size,
            .min = if (info.min > 0) info.min else info.size,
            .max = if (info.max > 0) info.max else info.size,
            .threshold = info.threshold,
            .scale = info.scale,
            .kind = info.kind,
        }) catch {};
    }
}

/// The icon theme the user chose: $WAYSTEP_ICON_THEME, GTK's
/// gtk-icon-theme-name, KDE's [Icons] Theme, else Adwaita.
fn userTheme(a: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, home: []const u8) []const u8 {
    if (env.get("WAYSTEP_ICON_THEME")) |t| if (t.len > 0) return t;
    const cfg = if (env.get("XDG_CONFIG_HOME")) |x| (if (x.len > 0) x else null) else null;
    const base = cfg orelse (std.fs.path.join(a, &.{ home, ".config" }) catch return "Adwaita");
    const files = [_]struct { []const u8, []const u8, []const u8 }{
        .{ "gtk-4.0/settings.ini", "Settings", "gtk-icon-theme-name" },
        .{ "gtk-3.0/settings.ini", "Settings", "gtk-icon-theme-name" },
        .{ "kdeglobals", "Icons", "Theme" },
    };
    for (files) |f| {
        const p = std.fs.path.join(a, &.{ base, f[0] }) catch continue;
        const data = std.Io.Dir.cwd().readFileAlloc(io, p, a, .limited(1 << 20)) catch continue;
        if (iniValue(data, f[1], f[2])) |v| return v;
    }
    return "Adwaita";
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

test "size distance" {
    const fixed: SubDir = .{ .path = "", .size = 32, .min = 32, .max = 32, .threshold = 2, .scale = 1, .kind = .fixed };
    try std.testing.expectEqual(@as(u32, 16), fixed.distance(48));
    const sc: SubDir = .{ .path = "", .size = 128, .min = 8, .max = 512, .threshold = 2, .scale = 1, .kind = .scalable };
    try std.testing.expectEqual(@as(u32, 0), sc.distance(48));
    const th: SubDir = .{ .path = "", .size = 32, .min = 32, .max = 32, .threshold = 2, .scale = 1, .kind = .threshold };
    try std.testing.expectEqual(@as(u32, 0), th.distance(34));
    try std.testing.expectEqual(@as(u32, 1), th.distance(35));
    try std.testing.expectEqual(@as(u32, 1), th.distance(29));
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
